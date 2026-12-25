import Combine
import CoreBluetooth
import Foundation
import UIKit
import WhoopProtocol
import WhoopStore

/// Sends the clock, level, effort and steps to the owner's own desk display over Bluetooth, and on request
/// reads back what that display measured: its room readings and its focus timer's phases.
///
/// ISOLATED from the strap: its own `CBCentralManager`, its own restore identifier, no reference to
/// `BLEManager`. OFF BY DEFAULT, and while it is off there is no central, no scan and no connection. The bytes,
/// and every "is a send due?" decision, live in `DisplayMessage` and `DisplayHistory`; what is read back stays
/// in the app's own store on this phone.
@MainActor
final class DisplayLink: NSObject, ObservableObject {
    static let shared = DisplayLink()

    enum Status: Equatable {
        case off
        case notPaired
        case searching
        /// Found, and waiting for the code from the display to be typed into iOS's own prompt.
        case pairing
        /// The link is up, but nothing has been confirmed on it yet.
        case connecting
        case connected
        case notNearby
        /// The stored pairing no longer works; retrying cannot fix it.
        case needsPairing
        case bluetoothOff
        case bluetoothNotAllowed
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var isEnabled: Bool
    /// When the display last CONFIRMED a Telos message.
    @Published private(set) var lastConfirmedAt: Date?
    /// The last failure exactly as iOS reported it (error domain and code), or nil since the last success.
    @Published private(set) var lastError: String?
    /// The display offers no history: older firmware, or iOS still holds the list from the first pairing.
    @Published private(set) var historyMissing = false

    var isPaired: Bool { pairedID != nil }

    // MARK: - Persisted state

    private enum Key {
        static let enabled = "displayLink.enabled"
        static let peripheral = "displayLink.peripheral"
        static let needsPairing = "displayLink.needsPairing"
        static let lastConfirmedAt = "displayLink.lastConfirmedAt"
    }

    private let defaults = UserDefaults.standard

    private var pairedID: UUID? {
        get { defaults.string(forKey: Key.peripheral).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Key.peripheral) }
    }

    /// Persisted, so a relaunch does not start retrying a pairing that is known to be dead.
    private var needsPairing: Bool {
        get { defaults.bool(forKey: Key.needsPairing) }
        set { defaults.set(newValue, forKey: Key.needsPairing) }
    }

    // MARK: - Link state

    /// Must differ from the strap's and the ring's: two centrals may never share one.
    private static let restoreID = "com.openwhoop.ble.display"
    private static let serviceUUID = CBUUID(string: DisplayMessage.serviceUUID)
    private static let characteristicUUID = CBUUID(string: DisplayMessage.characteristicUUID)
    private static let historyUUID = CBUUID(string: DisplayMessage.historyCharacteristicUUID)
    /// How long a pairing may search, and then again how long it may take from being found to confirmed.
    private static let pairingStepTimeout: TimeInterval = 60
    /// After the display rejects a write, how long to hold off before trying again on the same link.
    private static let rejectedWriteHold: TimeInterval = 60
    /// The shortest time between two history requests on one link.
    private static let historyRetry: TimeInterval = 30
    /// After the display refuses a history request, how long to hold off.
    private static let historyRefusedHold: TimeInterval = 600
    /// Packets are stored together once none has followed for this long, or once this many are waiting.
    private static let historyFlushDelay: TimeInterval = 1
    private static let historyFlushEntries = 2_000

    private enum Write {
        case clock
        case telos(Data)
        case history(Data)
    }

    private var central: CBCentralManager?
    private var display: CBPeripheral?
    private var characteristic: CBCharacteristic?
    /// The one write on the wire. A newer state needs no queue: each message is built from the snapshot at
    /// the moment it is sent, and `sendIfNeeded` looks again once this one is answered.
    private var inFlight: Write?
    private var confirmed: DisplayMessage.Confirmed?
    private var holdWritesUntil: Date = .distantPast

    // History, for the current link only.
    private var historyCharacteristic: CBCharacteristic?
    private var historySubscribed = false
    /// A request is wanted: on a fresh subscription, and again after a damaged run.
    private var historyDue = false
    private var historyRequestedAt: Date = .distantPast
    private var historyReader: DisplayHistory.Reader?
    private var pendingRoom: [DisplayRoomSample] = []
    private var pendingPhases: [DisplayPhase] = []
    private var pendingSkipped = 0
    private var historyFlush: Task<Void, Never>?
    private var historyWake: Task<Void, Never>?
    /// Writes to the store run one after the other, and a new request waits for the last one.
    private var historyStoring: Task<Void, Never>?

    private var isPairing = false
    private var pairingTimeout: Task<Void, Never>?

    private var linkUpAt: Date?
    private var shortLinksInARow = 0
    /// iOS refused the delayed connect option once; fall back to a timer from then on.
    private var startDelayRefused = false
    private var delayedConnect: Task<Void, Never>?

    private var live: LiveState?
    private var repo: Repository?
    private var triggers = Set<AnyCancellable>()

    private override init() {
        isEnabled = UserDefaults.standard.bool(forKey: Key.enabled)
        super.init()
        lastConfirmedAt = defaults.object(forKey: Key.lastConfirmedAt) as? Date
    }

    // MARK: - Lifecycle

    /// Called once, early in the launch: iOS hands a restored link only to a central that exists again by then.
    func start(live: LiveState, repo: Repository) {
        guard self.live == nil else { return }
        self.live = live
        self.repo = repo
        if isEnabled { activate() }
    }

    func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        isEnabled = on
        defaults.set(on, forKey: Key.enabled)
        if on {
            // Switching it on is a deliberate request, so a pairing marked dead gets one more try.
            needsPairing = false
            activate()
        } else {
            deactivate()
        }
    }

    private func activate() {
        observeTriggers()
        // Without a paired display there is nothing to connect to: the central waits for "Pair".
        if pairedID != nil, !needsPairing { makeCentralIfNeeded() }
        refreshIdleStatus()
    }

    private func deactivate() {
        triggers.removeAll()
        endPairing()
        dropLink()
        central?.delegate = nil
        central = nil
        shortLinksInARow = 0
        lastError = nil
        status = .off
    }

    private func makeCentralIfNeeded() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: nil,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID])
    }

    /// Stop scanning, cancel any connection AND any connect request still pending, and forget the link.
    private func dropLink() {
        delayedConnect?.cancel()
        delayedConnect = nil
        if let central, central.state == .poweredOn {
            central.stopScan()
            if let display { central.cancelPeripheralConnection(display) }
        }
        display?.delegate = nil
        display = nil
        clearSession()
    }

    /// Forget what belongs to one connection only.
    private func clearSession() {
        characteristic = nil
        inFlight = nil
        confirmed = nil
        holdWritesUntil = .distantPast
        linkUpAt = nil
        clearHistorySession()
    }

    private func clearHistorySession() {
        // Whatever arrived intact is kept; the next request goes on from there.
        flushHistory()
        historyCharacteristic = nil
        historySubscribed = false
        historyDue = false
        historyRequestedAt = .distantPast
        historyReader = nil
        historyWake?.cancel()
        historyWake = nil
    }

    /// The status while no link is up and no pairing runs.
    private func refreshIdleStatus() {
        guard isEnabled else { status = .off; return }
        switch central?.state {
        case .poweredOff?: status = .bluetoothOff
        case .unauthorized?: status = .bluetoothNotAllowed
        default:
            if needsPairing {
                status = .needsPairing
            } else {
                status = pairedID == nil ? .notPaired : .notNearby
            }
        }
    }

    // MARK: - Pairing

    /// Look for the display and pair with it. Only ever from the button, with the app open.
    func pair() {
        guard isEnabled, !isPairing else { return }
        dropLink()
        pairedID = nil
        needsPairing = false
        shortLinksInARow = 0
        lastError = nil
        isPairing = true
        status = .searching
        armPairingTimeout()
        makeCentralIfNeeded()
        searchForDisplay()
    }

    /// One more try with the pairing as it is, for a link that failed once although iOS still knows the display.
    func retryPairing() {
        guard isEnabled, needsPairing, pairedID != nil, !isPairing else { return }
        needsPairing = false
        shortLinksInARow = 0
        lastError = nil
        makeCentralIfNeeded()
        refreshIdleStatus()
        connectToPaired()
    }

    /// Remove the stored display. What it measured stays stored. iOS keeps its own pairing entry, which only the owner can remove.
    func forget() {
        endPairing()
        dropLink()
        pairedID = nil
        needsPairing = false
        shortLinksInARow = 0
        lastError = nil
        lastConfirmedAt = nil
        historyMissing = false
        defaults.removeObject(forKey: Key.lastConfirmedAt)
        refreshIdleStatus()
    }

    private func searchForDisplay() {
        guard isPairing, let central else { return }
        switch central.state {
        case .poweredOn:
            guard display == nil else { return }
            central.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
        case .poweredOff, .unauthorized, .unsupported:
            endPairing()
            dropLink()
            refreshIdleStatus()
        default:
            break   // still starting up: `centralManagerDidUpdateState` comes back here
        }
    }

    private func armPairingTimeout() {
        pairingTimeout?.cancel()
        pairingTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pairingStepTimeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isPairing else { return }
            self.failPairing(self.display == nil
                ? String(localized: "No display found within 60 seconds.")
                : String(localized: "The display was found, but pairing did not finish in time."))
        }
    }

    private func endPairing() {
        isPairing = false
        pairingTimeout?.cancel()
        pairingTimeout = nil
    }

    private func failPairing(_ reason: String) {
        log("pairing failed: \(reason)")
        endPairing()
        dropLink()
        lastError = reason
        refreshIdleStatus()
    }

    private func finishPairing(with peripheral: CBPeripheral) {
        endPairing()
        pairedID = peripheral.identifier
        log("paired")
    }

    // MARK: - Connecting

    /// Leave a connect request with iOS. It never expires, also survives the app being suspended, and is
    /// honoured as soon as the display is in range, so no scan is needed.
    private func connectToPaired() {
        guard isEnabled, !isPairing, !needsPairing, let id = pairedID,
              let central, central.state == .poweredOn else { return }
        delayedConnect?.cancel()
        delayedConnect = nil
        guard let target = central.retrievePeripherals(withIdentifiers: [id]).first else {
            markNeedsPairing(String(localized: "iOS no longer knows this display."))
            return
        }
        display = target
        target.delegate = self
        if target.state == .connected {
            linkIsUp(target)
            return
        }
        status = .notNearby
        let delay = DisplayMessage.reconnectDelay(shortLinksInARow: shortLinksInARow)
        if delay == 0 {
            central.connect(target, options: nil)
        } else if !startDelayRefused {
            // The delay is iOS's to keep, so it also runs out while the app is suspended.
            central.connect(target, options: [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: delay)])
        } else {
            delayedConnect = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self, self.display === target else { return }
                self.central?.connect(target, options: nil)
            }
        }
    }

    /// The display cuts an unencrypted link after ten seconds, so go straight for the characteristic.
    private func linkIsUp(_ peripheral: CBPeripheral) {
        clearSession()
        linkUpAt = Date()
        status = isPairing ? .pairing : .connecting
        peripheral.discoverServices([Self.serviceUUID])
    }

    private func linkIsDown(_ error: Error?) {
        if let linkUpAt, Date().timeIntervalSince(linkUpAt) >= DisplayMessage.shortLink {
            shortLinksInARow = 0
        } else {
            shortLinksInARow += 1
        }
        clearSession()
        if let error { lastError = Self.code(of: error) }
        if isPairing {
            failPairing(error.map(Self.code(of:))
                ?? String(localized: "The display ended the connection."))
        } else if let error, Self.isPairingInvalid(error) {
            markNeedsPairing(Self.code(of: error))
        } else {
            connectToPaired()
        }
    }

    private func markNeedsPairing(_ reason: String) {
        log("pairing no longer valid: \(reason)")
        needsPairing = true
        dropLink()
        lastError = reason
        refreshIdleStatus()
    }

    private nonisolated static func isPairingInvalid(_ error: Error) -> Bool {
        if let error = error as? CBError {
            return error.code == .peerRemovedPairingInformation || error.code == .encryptionTimedOut
        }
        if let error = error as? CBATTError {
            return error.code == .insufficientAuthentication || error.code == .insufficientEncryption
        }
        return false
    }

    /// Domain and number, exactly as iOS reported them: what the owner needs to look the failure up.
    private nonisolated static func code(of error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    // MARK: - Sending

    /// Everything that could make a send due. In the background iOS may suspend the app at any time, so this
    /// hangs on events that arrive anyway (the strap's above all) and not on the timer, which only helps
    /// while the app happens to be running.
    private func observeTriggers() {
        guard triggers.isEmpty, let live, let repo else { return }

        let ticks: [AnyPublisher<Void, Never>] = [
            live.$heartRate.map { _ in () }.eraseToAnyPublisher(),
            live.$batteryPct.map { _ in () }.eraseToAnyPublisher(),
            live.$connected.map { _ in () }.eraseToAnyPublisher(),
            repo.$refreshSeq.map { _ in () }.eraseToAnyPublisher(),
            Timer.publish(every: 60, tolerance: 10, on: .main, in: .common).autoconnect()
                .map { _ in () }.eraseToAnyPublisher(),
        ]
        // `@Published` fires before the value is set; the throttle and the extra hop both land after it.
        Publishers.MergeMany(ticks)
            .throttle(for: .seconds(60), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sendIfNeeded() }
            .store(in: &triggers)

        let center = NotificationCenter.default
        let moments: [Notification.Name] = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.significantTimeChangeNotification,
            .NSCalendarDayChanged,
            .NSSystemTimeZoneDidChange,
        ]
        Publishers.MergeMany(moments.map { center.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sendIfNeeded() }
            .store(in: &triggers)
        // A clock moved FORWARD within the same day is the one change `sendReason` cannot see by itself.
        center.publisher(for: .NSSystemClockDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.confirmed = nil
                self?.sendIfNeeded()
            }
            .store(in: &triggers)
    }

    /// The widget snapshot was just written: the figures may have changed.
    func snapshotStored() {
        guard isEnabled, characteristic != nil else { return }
        sendIfNeeded()
    }

    /// Send the clock and then the figures, if anything is due. Safe to call at any time and as often as wanted.
    private func sendIfNeeded() {
        guard inFlight == nil, characteristic != nil, !isPairing, Date() >= holdWritesUntil else { return }
        let telos = DisplayMessage.telos(snapshot: WidgetSnapshot.load())
        guard DisplayMessage.sendReason(telos: telos, confirmed: confirmed) != nil else {
            // The figures come first; the history asks only when they are up to date.
            requestHistoryIfDue()
            return
        }
        write(.clock)
    }

    private func write(_ message: Write) {
        guard let display, display.state == .connected, let characteristic else { return }
        inFlight = message
        switch message {
        case .clock:
            display.writeValue(DisplayMessage.clock(), for: characteristic, type: .withResponse)
        case .telos(let data), .history(let data):
            display.writeValue(data, for: characteristic, type: .withResponse)
        }
    }

    private func writeConfirmed(_ message: Write, on peripheral: CBPeripheral) {
        if lastError != nil { lastError = nil }
        if status != .connected { status = .connected }
        switch message {
        case .clock:
            if isPairing { finishPairing(with: peripheral) }
            subscribeToHistory(on: peripheral)
            // Built only now, so a figure that moved while the clock was on its way is already in it.
            write(.telos(DisplayMessage.telos(snapshot: WidgetSnapshot.load())))
        case .telos(let data):
            let now = Date()
            if confirmed == nil { log("write confirmed") }
            confirmed = DisplayMessage.Confirmed(telos: data, at: now)
            lastConfirmedAt = now
            defaults.set(now, forKey: Key.lastConfirmedAt)
            sendIfNeeded()
        case .history:
            sendIfNeeded()
        }
    }

    private func writeRejected(_ error: Error, of message: Write) {
        let code = Self.code(of: error)
        log("write rejected: \(code)")
        if isPairing {
            failPairing(code)
        } else if Self.isPairingInvalid(error) {
            markNeedsPairing(code)
        } else if case .history = message {
            // The figures must not wait for a refused request; ask again much later.
            historyReader = nil
            historyDue = true
            historyRequestedAt = Date().addingTimeInterval(Self.historyRefusedHold - Self.historyRetry)
        } else {
            lastError = code
            holdWritesUntil = Date().addingTimeInterval(Self.rejectedWriteHold)
        }
    }

    // MARK: - Reading back the history

    /// Only after a confirmed write: the link is encrypted then, and the display sends on no other.
    private func subscribeToHistory(on peripheral: CBPeripheral) {
        guard let historyCharacteristic, !historySubscribed else { return }
        if historyCharacteristic.isNotifying {
            // A link iOS restored is still subscribed. The figures being written now lead on to the request.
            historySubscribed = true
            historyDue = true
        } else {
            peripheral.setNotifyValue(true, for: historyCharacteristic)
        }
    }

    /// Ask for everything newer than what is stored. The answer starts a fresh sequence.
    private func requestHistoryIfDue() {
        guard historySubscribed, historyDue, inFlight == nil else { return }
        let wait = historyRequestedAt.addingTimeInterval(Self.historyRetry).timeIntervalSinceNow
        guard wait <= 0 else {
            wakeForHistory(after: wait)
            return
        }
        historyDue = false
        historyRequestedAt = Date()
        let link = historyCharacteristic
        Task { [weak self] in
            guard let self else { return }
            // The last packets must be stored first, or "since" would ask for them again.
            await self.historyStoring?.value
            guard let store = await self.repo?.storeHandle() else { return self.historyFailed("store not available") }
            let now = Int(Date().timeIntervalSince1970)
            do {
                let newest = try await store.displayHistoryNewest(now: now)
                guard self.historySubscribed, self.historyCharacteristic === link else { return }
                // A write of the figures may have started meanwhile; its confirmation comes back here.
                guard self.inFlight == nil else {
                    self.historyRequestedAt = .distantPast
                    self.historyDue = true
                    return
                }
                self.historyReader = DisplayHistory.Reader()
                self.write(.history(Data(DisplayHistory.request(roomSince: newest.room, phasesSince: newest.phase, now: now))))
            } catch {
                self.historyFailed("store read \(Self.code(of: error))")
            }
        }
    }

    private func wakeForHistory(after seconds: TimeInterval) {
        guard historyWake == nil else { return }
        historyWake = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.historyWake = nil
            self.sendIfNeeded()
        }
    }

    /// Discard the rest of this run and ask again from what is stored, no sooner than `historyRetry`.
    private func historyFailed(_ reason: String) {
        log("history: \(reason), asking again")
        historyReader = nil
        guard historySubscribed else { return }
        historyDue = true
        sendIfNeeded()
    }

    private func historyArrived(_ data: Data) {
        guard var reader = historyReader else { return }
        do {
            let packet = try reader.read([UInt8](data), now: Int(Date().timeIntervalSince1970))
            historyReader = reader
            switch packet {
            case .room(let samples, let skipped)?:
                pendingRoom += samples
                pendingSkipped += skipped
                flushHistorySoon()
            case .phases(let phases, let skipped)?:
                pendingPhases += phases
                pendingSkipped += skipped
                flushHistorySoon()
            case .status?:
                flushHistory()
                // It also wakes a suspended app every few minutes: the moment to bring the figures up to date.
                sendIfNeeded()
            case .unknown?:
                break
            case nil:
                // Packets go by, but the answer to our request never began.
                if reader.isIntact, Date().timeIntervalSince(historyRequestedAt) >= Self.historyRetry {
                    historyFailed("no first packet")
                }
            }
        } catch {
            flushHistory()
            historyFailed("damaged packet (\(error))")
        }
    }

    private func flushHistorySoon() {
        historyFlush?.cancel()
        if pendingRoom.count + pendingPhases.count >= Self.historyFlushEntries {
            flushHistory()
            return
        }
        historyFlush = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.historyFlushDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.flushHistory()
        }
    }

    /// Store what has arrived, in one transaction.
    private func flushHistory() {
        historyFlush?.cancel()
        historyFlush = nil
        guard !pendingRoom.isEmpty || !pendingPhases.isEmpty || pendingSkipped > 0 else { return }
        let room = pendingRoom, phases = pendingPhases, skipped = pendingSkipped
        pendingRoom = []
        pendingPhases = []
        pendingSkipped = 0
        let previous = historyStoring
        // Finishing the write must not depend on iOS leaving the app awake.
        let background = UIApplication.shared.beginBackgroundTask(withName: "display history")
        historyStoring = Task { [weak self] in
            await previous?.value
            if let self, let store = await self.repo?.storeHandle() {
                do {
                    try await store.upsertDisplayHistory(room: room, phases: phases)
                    // Not for the single reading that follows every five minutes.
                    if room.count > 1 || !phases.isEmpty || skipped > 0 {
                        self.log("history: stored \(room.count) room entries, \(phases.count) phases, skipped \(skipped)")
                    }
                    if !room.isEmpty || !phases.isEmpty {
                        NotificationCenter.default.post(name: .displayHistoryStored, object: nil)
                    }
                } catch {
                    self.historyFailed("store write \(Self.code(of: error))")
                }
            }
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
    }

    /// Never the display's identifier and never a figure: this log is meant to be shared.
    private func log(_ line: String) {
        live?.append(log: "Display: \(line)")
    }
}

// MARK: - CBCentralManagerDelegate

extension DisplayLink: @preconcurrency CBCentralManagerDelegate {
    /// iOS relaunched the app for this link. Arrives before the radio reports `poweredOn`, and no command may
    /// be given until then, so the peripheral is only adopted here; `centralManagerDidUpdateState` goes on.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard let match = restored.first(where: { $0.identifier == pairedID }) else { return }
        display = match
        match.delegate = self
        log("restored by iOS")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            // Every link and every pending connect is void now, and iOS does not always say so one by one.
            clearSession()
            if isPairing { searchForDisplay() } else { refreshIdleStatus() }
            return
        }
        if isPairing {
            searchForDisplay()
        } else {
            refreshIdleStatus()
            connectToPaired()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard isPairing, display == nil else { return }
        central.stopScan()
        display = peripheral
        peripheral.delegate = self
        status = .pairing
        armPairingTimeout()
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == display?.identifier else { return }
        log("connected")
        linkIsUp(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == display?.identifier else { return }
        log("connect failed: \(error.map(Self.code(of:)) ?? "no error given")")
        if (error as? CBError)?.code == .invalidParameters { startDelayRefused = true }
        linkIsDown(error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == display?.identifier else { return }
        log("disconnected: \(error.map(Self.code(of:)) ?? "no error given")")
        linkIsDown(error)
    }
}

// MARK: - CBPeripheralDelegate

extension DisplayLink: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == display?.identifier else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            discoveryFailed(error, on: peripheral)
            return
        }
        peripheral.discoverCharacteristics([Self.characteristicUUID, Self.historyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral.identifier == display?.identifier else { return }
        guard let found = service.characteristics?.first(where: { $0.uuid == Self.characteristicUUID }),
              found.properties.contains(.write) else {
            discoveryFailed(error, on: peripheral)
            return
        }
        characteristic = found
        // Optional: without it everything works as before, there is only no history.
        historyCharacteristic = service.characteristics?.first(where: {
            $0.uuid == Self.historyUUID && $0.properties.contains(.notify)
        })
        historyMissing = historyCharacteristic == nil
        // Writing to the protected characteristic is also what makes iOS ask for the code while pairing.
        write(.clock)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peripheral.identifier == display?.identifier,
              invalidatedServices.contains(where: { $0.uuid == Self.serviceUUID }) else { return }
        characteristic = nil
        inFlight = nil
        clearHistorySession()
        peripheral.discoverServices([Self.serviceUUID])
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == display?.identifier, let message = inFlight else { return }
        inFlight = nil
        if let error {
            writeRejected(error, of: message)
        } else {
            writeConfirmed(message, on: peripheral)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peripheral.identifier == display?.identifier, characteristic.uuid == Self.historyUUID else { return }
        if let error {
            // The figures do not depend on it; the next link tries again.
            log("history: subscription failed: \(Self.code(of: error))")
        } else if characteristic.isNotifying {
            historySubscribed = true
            historyDue = true
            sendIfNeeded()
        } else {
            historySubscribed = false
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == display?.identifier, characteristic.uuid == Self.historyUUID,
              error == nil, let data = characteristic.value else { return }
        historyArrived(data)
    }

    private func discoveryFailed(_ error: Error?, on peripheral: CBPeripheral) {
        let reason = error.map(Self.code(of:))
            ?? String(localized: "The display does not offer the expected Bluetooth service.")
        log("discovery failed: \(reason)")
        if isPairing {
            failPairing(reason)
        } else {
            lastError = reason
            // Ends in `didDisconnectPeripheral`, which reconnects with a growing delay.
            central?.cancelPeripheralConnection(peripheral)
        }
    }
}

import Foundation

/// The wire format of the desk display: the ONE place that knows its UUIDs, byte layout and limits.
///
/// The display is the owner's own BLE peripheral. This is what the app WRITES to it; what the display hands
/// back on request is `DisplayHistory` (WhoopProtocol). The format is fixed by the display's firmware: one
/// message per write, exact length, little-endian. A value outside its limits
/// makes the display drop the WHOLE message without telling us, so every figure is clamped here.
///
/// Pure Foundation (no CoreBluetooth), so the bytes and every "do we have to send now?" decision are testable.
/// Nothing is computed: every figure is one the app already published into `WidgetSnapshot`.
public enum DisplayMessage {

    // MARK: - Identity

    public static let serviceUUID = "7E105A00-3C1D-4B7E-9A52-6D1F0C8E2B01"
    public static let characteristicUUID = "7E105A01-3C1D-4B7E-9A52-6D1F0C8E2B01"
    /// Notify only, and silent until asked. A display with older firmware does not have it.
    public static let historyCharacteristicUUID = "7E105A02-3C1D-4B7E-9A52-6D1F0C8E2B01"

    // MARK: - Layout

    static let clockKind: UInt8 = 1
    static let telosKind: UInt8 = 2

    static let missingU8 = UInt8.max
    static let missingU16 = UInt16.max
    static let missingU32 = UInt32.max
    static let missingI16 = Int16.min

    static let maxLevel = 999
    static let maxEffort = 100
    static let maxSteps = 99_999

    /// Kind 1, 3 bytes: minutes since LOCAL midnight. Read off the wall clock rather than counted from the
    /// start of the day, which is an hour out after a daylight-saving change.
    public static func clock(now: Date = Date(), calendar: Calendar = .current) -> Data {
        let c = calendar.dateComponents([.hour, .minute], from: now)
        var data = Data([clockKind])
        append(UInt16(clamp((c.hour ?? 0) * 60 + (c.minute ?? 0), to: 1_439)), to: &data)
        return data
    }

    /// Kind 2, 16 bytes: level, effort, effort target, level delta (always "missing"), steps, step goal.
    ///
    /// Whether each figure is TODAY's is decided on every call, never remembered: nothing runs at midnight
    /// to clear the snapshot, so a cached answer would leave yesterday's number on the desk.
    public static func telos(snapshot: WidgetSnapshot?, now: Date = Date(),
                             calendar: Calendar = .current) -> Data {
        var level: Int?
        if case .level(let l) = WidgetSnapshot.levelRender(snapshot: snapshot, now: now, calendar: calendar),
           l.isToday {
            level = l.value
        }
        let effortIsCurrent = snapshot?.stripEffortIsCurrent(now: now, calendar: calendar) ?? false
        // In tenths, as the display shows it. A snapshot from an older build has only the whole number.
        let effort = effortIsCurrent
            ? snapshot?.effortTodayExact.flatMap(tenths) ?? snapshot?.effortToday.map { clamp($0, to: maxEffort) * 10 }
            : nil
        let target = effortIsCurrent ? snapshot?.effortTarget : nil
        let steps = snapshot?.stripSteps(now: now, calendar: calendar)

        var data = Data([telosKind])
        append(level.map { UInt16(clamp($0, to: maxLevel)) } ?? missingU16, to: &data)
        append(effort.map { UInt16($0) } ?? missingU16, to: &data)
        append(target.map { UInt8(clamp($0, to: maxEffort)) } ?? missingU8, to: &data)
        append(missingI16, to: &data)
        append(steps.map { UInt32(clamp($0, to: maxSteps)) } ?? missingU32, to: &data)
        append(UInt32(clamp(WidgetSnapshot.stepsGoal, to: maxSteps)), to: &data)
        return data
    }

    private static func clamp(_ value: Int, to upper: Int) -> Int { min(max(value, 0), upper) }

    /// A 0–100 effort in tenths, inside the display's limits, or nil when it is not a number.
    private static func tenths(_ effort: Double) -> Int? {
        guard effort.isFinite else { return nil }
        return Int((min(max(effort, 0), Double(maxEffort)) * 10).rounded())
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    // MARK: - When to send

    /// The last Telos message the display CONFIRMED on the current link, and the local day and UTC offset it
    /// was sent under. A fresh link has none, so everything goes out again.
    public struct Confirmed: Equatable {
        public let telos: Data
        public let at: Date
        public let day: String
        public let utcOffset: Int

        public init(telos: Data, at: Date, calendar: Calendar = .current) {
            self.telos = telos
            self.at = at
            self.day = WidgetSnapshot.dayKey(at, calendar: calendar)
            self.utcOffset = calendar.timeZone.secondsFromGMT(for: at)
        }
    }

    public enum SendReason: Equatable {
        case newLink
        case changed
        /// The day, the time zone or the phone's clock moved, so the display's clock may be wrong.
        case clockMoved
        case repeatDue
    }

    /// The display blanks its figures after 60 minutes of silence, so an unchanged message is repeated well
    /// inside that.
    public static let repeatAfter: TimeInterval = 15 * 60

    /// Why a message has to go out now, or nil when the display is already up to date.
    public static func sendReason(telos: Data, confirmed: Confirmed?, now: Date = Date(),
                                  calendar: Calendar = .current) -> SendReason? {
        guard let confirmed else { return .newLink }
        if telos != confirmed.telos { return .changed }
        // `now < at` is a clock set BACK. Without it the repeat would wait until the old time came round.
        if now < confirmed.at
            || confirmed.day != WidgetSnapshot.dayKey(now, calendar: calendar)
            || confirmed.utcOffset != calendar.timeZone.secondsFromGMT(for: now) {
            return .clockMoved
        }
        return now.timeIntervalSince(confirmed.at) >= repeatAfter ? .repeatDue : nil
    }

    // MARK: - When to reconnect

    /// A link shorter than this counts as "dropped right after connecting".
    public static let shortLink: TimeInterval = 15

    /// How long to wait before the next connect, given how many links in a row were dropped right after
    /// connecting. The first drop reconnects at once; a display that keeps refusing us is not hammered.
    public static func reconnectDelay(shortLinksInARow: Int) -> TimeInterval {
        switch shortLinksInARow {
        case ..<2: return 0
        case 2: return 5
        case 3: return 30
        case 4: return 120
        default: return 600
        }
    }
}

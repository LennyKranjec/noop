import Foundation

// DisplayHistory.swift — what the owner's own desk display hands back: its room readings and its focus
// timer's phases.
//
// The format is fixed by the display's firmware. Everything is little-endian and every time is a u32 of
// unix seconds. Pure Foundation: no Bluetooth here, so the bytes, the checksum, the sequence and every
// limit are testable.
//
// The display sends oldest first: all room readings, then all phases, then one status packet. After that
// each new entry follows by itself. Entries are keyed by their time, so storing one twice is harmless, and
// it does happen: a request "since" a time newer than anything the display holds is answered with all of it.

/// One 5-minute average of the room. A reading the display did not have is nil, never 0.
public struct DisplayRoomSample: Equatable, Sendable {
    /// Start of the five minutes, divisible by 300.
    public let ts: Int
    public let co2Ppm: Int?
    /// Tenths of a degree Celsius, as the display measured it.
    public let temperatureDeciC: Int?
    public let humidityPct: Int?
    public let lux: Int?

    public init(ts: Int, co2Ppm: Int?, temperatureDeciC: Int?, humidityPct: Int?, lux: Int?) {
        self.ts = ts
        self.co2Ppm = co2Ppm
        self.temperatureDeciC = temperatureDeciC
        self.humidityPct = humidityPct
        self.lux = lux
    }

    public var temperatureC: Double? { temperatureDeciC.map { Double($0) / 10 } }
}

/// One finished phase of the display's focus timer.
public struct DisplayPhase: Equatable, Sendable {
    public enum Kind: Int, Sendable {
        case study = 1
        case pause = 2
    }

    /// When the phase ended: its key.
    public let endTs: Int
    public let startTs: Int
    public let kind: Kind
    /// Bit 0: the timer was forgotten and stopped itself an hour past its goal. Bit 1: the power went, so the
    /// end may be up to five minutes early.
    public let flags: Int
    public let plannedMin: Int

    public init(endTs: Int, startTs: Int, kind: Kind, flags: Int, plannedMin: Int) {
        self.endTs = endTs
        self.startTs = startTs
        self.kind = kind
        self.flags = flags
        self.plannedMin = plannedMin
    }

    public var stoppedItself: Bool { flags & 1 != 0 }
    public var endedByPowerLoss: Bool { flags & 2 != 0 }
}

public enum DisplayHistory {

    // MARK: - Layout

    static let requestKind: UInt8 = 4
    static let roomKind: UInt8 = 16
    static let statusKind: UInt8 = 17
    static let phaseKind: UInt8 = 18

    static let headerBytes = 2
    static let checksumBytes = 4
    static let roomBytes = 11
    static let phaseBytes = 12
    static let statusBytes = 8

    public static let roomStepSeconds = 300

    // MARK: - Limits an entry must keep to be stored

    static let maxFutureSeconds = 600
    static let co2Range = 250...10_000
    static let temperatureDeciRange = -200...600
    static let humidityRange = 0...100
    static let maxPhaseSeconds = 86_400

    // MARK: - The request

    /// Kind 4, 13 bytes: everything newer than the two newest stored times; 0 asks for all of it.
    public static func request(roomSince: Int, phasesSince: Int, now: Int) -> [UInt8] {
        [requestKind] + u32(roomSince) + u32(phasesSince) + u32(now)
    }

    private static func u32(_ value: Int) -> [UInt8] {
        let v = UInt32(clamping: value)
        return [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)]
    }

    // MARK: - The packets

    public enum Packet: Equatable, Sendable {
        /// `skipped` counts entries outside the limits, which are left out.
        case room([DisplayRoomSample], skipped: Int)
        case phases([DisplayPhase], skipped: Int)
        /// The phone now has everything; the newest times the display holds, 0 = none.
        case status(newestRoom: Int, newestPhase: Int)
        /// Intact, but of a kind this version does not know.
        case unknown(kind: Int)
    }

    /// Why a packet was refused. From here on nothing counts until a new request is answered.
    public enum Fault: Error, Equatable, Sendable {
        case length
        case checksum
        case sequence
    }

    /// Reads the packets that answer one request, in order.
    public struct Reader: Sendable {
        /// The next sequence number, or nil once a fault broke the run.
        private var expected: UInt8? = 0
        private var started = false

        public init() {}

        /// True while packets are taken: not after a fault.
        public var isIntact: Bool { expected != nil }

        /// One notification. nil = not part of this answer: packets of an earlier request still under way
        /// before the first one of this, or anything after a fault.
        public mutating func read(_ bytes: [UInt8], now: Int) throws -> Packet? {
            guard let expected else { return nil }
            do {
                let packet = try Self.checked(bytes)
                if !started, packet.sequence != 0 { return nil }
                guard packet.sequence == expected else { throw Fault.sequence }
                let decoded = try DisplayHistory.decode(kind: packet.kind, body: packet.body, now: now)
                started = true
                self.expected = expected &+ 1
                return decoded
            } catch {
                self.expected = nil
                throw error
            }
        }

        private static func checked(_ bytes: [UInt8]) throws -> (kind: UInt8, sequence: UInt8, body: [UInt8]) {
            guard bytes.count > headerBytes + checksumBytes else { throw Fault.length }
            let end = bytes.count - checksumBytes
            guard crc32(bytes, 0, end) == UInt32(DisplayHistory.u32(bytes, end)) else { throw Fault.checksum }
            return (bytes[0], bytes[1], Array(bytes[headerBytes..<end]))
        }
    }

    static func decode(kind: UInt8, body: [UInt8], now: Int) throws -> Packet {
        switch kind {
        case roomKind:
            let offsets = try entryOffsets(body, size: roomBytes)
            let samples = offsets.compactMap { roomSample(body, at: $0, now: now) }
            return .room(samples, skipped: offsets.count - samples.count)
        case phaseKind:
            let offsets = try entryOffsets(body, size: phaseBytes)
            let phases = offsets.compactMap { phase(body, at: $0, now: now) }
            return .phases(phases, skipped: offsets.count - phases.count)
        case statusKind:
            guard body.count == statusBytes else { throw Fault.length }
            return .status(newestRoom: u32(body, 0), newestPhase: u32(body, 4))
        default:
            return .unknown(kind: Int(kind))
        }
    }

    /// The offsets of the entries in a body, which must hold a whole number of them.
    private static func entryOffsets(_ body: [UInt8], size: Int) throws -> [Int] {
        guard !body.isEmpty, body.count % size == 0 else { throw Fault.length }
        return Array(stride(from: 0, to: body.count, by: size))
    }

    /// nil when the time itself is not usable. A single figure out of range is only that figure missing.
    private static func roomSample(_ b: [UInt8], at i: Int, now: Int) -> DisplayRoomSample? {
        let ts = u32(b, i)
        guard ts > 0, ts % roomStepSeconds == 0, ts <= now + maxFutureSeconds else { return nil }
        let co2 = u16(b, i + 4)
        let temperature = Int(Int16(bitPattern: UInt16(u16(b, i + 6))))
        let humidity = Int(b[i + 8])
        let lux = u16(b, i + 9)
        return DisplayRoomSample(
            ts: ts,
            co2Ppm: co2Range.contains(co2) && co2 != Int(UInt16.max) ? co2 : nil,
            temperatureDeciC: temperatureDeciRange.contains(temperature) ? temperature : nil,
            humidityPct: humidityRange.contains(humidity) ? humidity : nil,
            lux: lux == Int(UInt16.max) ? nil : lux)
    }

    private static func phase(_ b: [UInt8], at i: Int, now: Int) -> DisplayPhase? {
        let end = u32(b, i), start = u32(b, i + 4)
        guard let kind = DisplayPhase.Kind(rawValue: Int(b[i + 8])), start > 0, start < end,
              end - start <= maxPhaseSeconds, end <= now + maxFutureSeconds else { return nil }
        return DisplayPhase(endTs: end, startTs: start, kind: kind, flags: Int(b[i + 9]), plannedMin: u16(b, i + 10))
    }

    static func u16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }

    static func u32(_ b: [UInt8], _ i: Int) -> Int { u16(b, i) | u16(b, i + 2) << 16 }
}

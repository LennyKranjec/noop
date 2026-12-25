import XCTest
@testable import WhoopProtocol

/// The desk display's history, byte for byte. A wrong offset here would store plausible nonsense for years.
final class DisplayHistoryTests: XCTestCase {

    private let now = 1_766_700_000

    private func bytes(_ hex: String) -> [UInt8] { hex.split(separator: " ").map { UInt8($0, radix: 16)! } }

    private func le(_ value: Int, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    /// Header, body and a correct checksum.
    private func packet(_ kind: UInt8, _ sequence: UInt8, _ body: [UInt8]) -> [UInt8] {
        let head = [kind, sequence] + body
        return head + le(Int(crc32(head)), 4)
    }

    private func room(_ ts: Int, co2: Int = 812, temp: Int = 215, humidity: Int = 47, lux: Int = 130) -> [UInt8] {
        le(ts, 4) + le(co2, 2) + le(temp, 2) + [UInt8(humidity)] + le(lux, 2)
    }

    private func phase(end: Int, start: Int, kind: UInt8 = 1, flags: UInt8 = 0, planned: Int = 50) -> [UInt8] {
        le(end, 4) + le(start, 4) + [kind, flags] + le(planned, 2)
    }

    private func status(_ sequence: UInt8) -> [UInt8] { packet(17, sequence, le(now, 4) + le(0, 4)) }

    // MARK: - The protocol's own examples

    func testRequestForEverything() {
        XCTAssertEqual(DisplayHistory.request(roomSince: 0, phasesSince: 0, now: now),
                       bytes("04 00 00 00 00 00 00 00 00 E0 B3 4D 69"))
    }

    func testRequestPlacesBothTimes() {
        let request = DisplayHistory.request(roomSince: 0x0102_0304, phasesSince: 0x0A0B_0C0D, now: now)
        XCTAssertEqual(request, bytes("04 04 03 02 01 0D 0C 0B 0A E0 B3 4D 69"))
        XCTAssertEqual(request.count, 13)
    }

    func testStatusExample() throws {
        let example = bytes("11 00 E0 B3 4D 69 00 00 00 00 72 FE 4F 9E")
        XCTAssertEqual(status(0), example)
        var reader = DisplayHistory.Reader()
        XCTAssertEqual(try reader.read(example, now: now), .status(newestRoom: now, newestPhase: 0))
    }

    // MARK: - Room readings

    func testOneRoomReading() throws {
        var reader = DisplayHistory.Reader()
        XCTAssertEqual(try reader.read(packet(16, 0, room(now, co2: 1_240, temp: -35, humidity: 47, lux: 300)), now: now),
                       .room([DisplayRoomSample(ts: now, co2Ppm: 1_240, temperatureDeciC: -35, humidityPct: 47, lux: 300)],
                             skipped: 0))
    }

    func testTwentyTwoRoomReadings() throws {
        let times = (0..<22).map { now - 300 * (21 - $0) }
        let body = times.flatMap { room($0, co2: 600 + ($0 / 300) % 100) }
        XCTAssertEqual(packet(16, 0, body).count, 248)
        var reader = DisplayHistory.Reader()
        guard case .room(let samples, let skipped)? = try reader.read(packet(16, 0, body), now: now) else {
            return XCTFail("not a room packet")
        }
        XCTAssertEqual(samples.map(\.ts), times)
        XCTAssertEqual(samples.map { $0.co2Ppm ?? 0 }, times.map { 600 + ($0 / 300) % 100 })
        XCTAssertEqual(skipped, 0)
    }

    func testEveryMissingValueIsNilNotAFigure() throws {
        var reader = DisplayHistory.Reader()
        XCTAssertEqual(try reader.read(packet(16, 0, room(now, co2: 65_535, temp: -32_768, humidity: 255, lux: 65_535)),
                                       now: now),
                       .room([DisplayRoomSample(ts: now, co2Ppm: nil, temperatureDeciC: nil, humidityPct: nil, lux: nil)],
                             skipped: 0))
    }

    func testAFigureOutOfRangeIsMissingAndTheRestIsKept() throws {
        var reader = DisplayHistory.Reader()
        let body = room(now, co2: 100, temp: 700, humidity: 101, lux: 0)
        XCTAssertEqual(try reader.read(packet(16, 0, body), now: now),
                       .room([DisplayRoomSample(ts: now, co2Ppm: nil, temperatureDeciC: nil, humidityPct: nil, lux: 0)],
                             skipped: 0))
    }

    func testAReadingWithAnUnusableTimeIsSkipped() throws {
        var reader = DisplayHistory.Reader()
        let body = room(now + 1) + room(now + 900) + room(0) + room(now + 600)
        guard case .room(let samples, let skipped)? = try reader.read(packet(16, 0, body), now: now) else {
            return XCTFail("not a room packet")
        }
        XCTAssertEqual(samples.map(\.ts), [now + 600])
        XCTAssertEqual(skipped, 3)
    }

    // MARK: - Phases

    func testPhasesWithTheirFlags() throws {
        var reader = DisplayHistory.Reader()
        let body = phase(end: now, start: now - 3_000, planned: 50)
            + phase(end: now - 3_000, start: now - 3_300, kind: 2, flags: 3, planned: 5)
        guard case .phases(let phases, let skipped)? = try reader.read(packet(18, 0, body), now: now) else {
            return XCTFail("not a phase packet")
        }
        XCTAssertEqual(skipped, 0)
        XCTAssertEqual(phases[0], DisplayPhase(endTs: now, startTs: now - 3_000, kind: .study, flags: 0, plannedMin: 50))
        XCTAssertEqual(phases[1].kind, .pause)
        XCTAssertTrue(phases[1].stoppedItself)
        XCTAssertTrue(phases[1].endedByPowerLoss)
        XCTAssertFalse(phases[0].stoppedItself)
    }

    func testImpossiblePhasesAreSkipped() throws {
        var reader = DisplayHistory.Reader()
        let body = phase(end: now, start: now) + phase(end: now, start: now - 86_401)
            + phase(end: now, start: now - 600, kind: 3) + phase(end: now + 601, start: now)
            + phase(end: now, start: now - 86_400)
        guard case .phases(let phases, let skipped)? = try reader.read(packet(18, 0, body), now: now) else {
            return XCTFail("not a phase packet")
        }
        XCTAssertEqual(phases.map(\.startTs), [now - 86_400])
        XCTAssertEqual(skipped, 4)
    }

    // MARK: - Damaged runs

    func testWrongChecksumStopsTheRun() {
        var damaged = packet(16, 0, room(now))
        damaged[5] ^= 1
        var reader = DisplayHistory.Reader()
        XCTAssertThrowsError(try reader.read(damaged, now: now)) { XCTAssertEqual($0 as? DisplayHistory.Fault, .checksum) }
        XCTAssertFalse(reader.isIntact)
        // Everything after it is discarded too, however intact.
        XCTAssertNil(try reader.read(packet(16, 1, room(now)), now: now))
        XCTAssertNil(try reader.read(packet(16, 0, room(now)), now: now))
    }

    func testWrongLengths() {
        let wrong = [[], [16, 0], packet(16, 0, []), packet(16, 0, room(now) + [0]), packet(18, 0, room(now)),
                     packet(17, 0, le(now, 4))]
        for bytes in wrong {
            var reader = DisplayHistory.Reader()
            XCTAssertThrowsError(try reader.read(bytes, now: now)) { XCTAssertEqual($0 as? DisplayHistory.Fault, .length) }
        }
    }

    func testAGapInTheSequence() throws {
        var reader = DisplayHistory.Reader()
        XCTAssertNotNil(try reader.read(packet(16, 0, room(now)), now: now))
        XCTAssertThrowsError(try reader.read(packet(16, 2, room(now)), now: now)) {
            XCTAssertEqual($0 as? DisplayHistory.Fault, .sequence)
        }
        XCTAssertFalse(reader.isIntact)
    }

    /// Packets of the previous request can still be under way when the new one is answered.
    func testLeftoversBeforeTheFirstPacketAreIgnored() throws {
        var reader = DisplayHistory.Reader()
        XCTAssertNil(try reader.read(packet(16, 57, room(now)), now: now))
        XCTAssertTrue(reader.isIntact)
        XCTAssertNotNil(try reader.read(packet(16, 0, room(now)), now: now))
        XCTAssertNotNil(try reader.read(packet(16, 1, room(now)), now: now))
    }

    func testTheSequenceWrapsFrom255To0() throws {
        var reader = DisplayHistory.Reader()
        for n in 0..<600 {
            XCTAssertNotNil(try reader.read(packet(16, UInt8(n % 256), room(now)), now: now), "packet \(n)")
        }
        XCTAssertEqual(try reader.read(status(UInt8(600 % 256)), now: now), .status(newestRoom: now, newestPhase: 0))
    }

    func testAnUnknownKindKeepsTheRunIntact() throws {
        var reader = DisplayHistory.Reader()
        XCTAssertEqual(try reader.read(packet(40, 0, [1, 2, 3]), now: now), .unknown(kind: 40))
        XCTAssertEqual(try reader.read(status(1), now: now), .status(newestRoom: now, newestPhase: 0))
    }
}

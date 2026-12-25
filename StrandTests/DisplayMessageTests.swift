import Foundation
import XCTest

/// The desk display's bytes, pinned. The display drops a malformed message silently, so nothing but these
/// tests would ever notice a wrong offset or a figure outside its limits.
final class DisplayMessageTests: XCTestCase {

    /// Fixed zone, so the clock and the day boundary are the same wherever this runs.
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()

    private func date(_ key: String, _ hour: Int = 14, _ minute: Int = 5) -> Date {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2],
                                                  hour: hour, minute: minute))!
    }

    private let today = "2026-03-10"
    private let yesterday = "2026-03-09"

    private func snapshot(level: Int? = 87, levelDay: String? = "2026-03-10", published: Bool = true,
                          effort: Int? = 42, target: Int? = 65, effortDay: String? = "2026-03-10",
                          steps: Int? = 8_420, stepsDay: String? = "2026-03-10") -> WidgetSnapshot {
        var snap = WidgetSnapshot(recovery: nil, bpm: nil, batteryPct: nil, bonded: false,
                                  updated: date("2026-03-10"))
        snap.levelValue = level
        snap.levelDay = levelDay
        snap.levelPublishedAt = published ? date("2026-03-10") : nil
        snap.effortToday = effort
        snap.effortTarget = target
        snap.effortDay = effortDay
        snap.stepsToday = steps
        snap.stepsDay = stepsDay
        return snap
    }

    private func telos(_ snap: WidgetSnapshot?, at now: Date? = nil) -> [UInt8] {
        [UInt8](DisplayMessage.telos(snapshot: snap, now: now ?? date(today), calendar: calendar))
    }

    private func clock(_ now: Date) -> [UInt8] {
        [UInt8](DisplayMessage.clock(now: now, calendar: calendar))
    }

    private func bytes(_ hex: String) -> [UInt8] {
        hex.split(separator: " ").map { UInt8($0, radix: 16)! }
    }

    private let missing16: [UInt8] = [0xFF, 0xFF]
    private let missing32: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]

    // MARK: - The protocol's own examples

    func testClockExample() {
        XCTAssertEqual(clock(date(today, 14, 5)), bytes("01 4D 03"))
    }

    func testTelosExample() {
        XCTAssertEqual(telos(snapshot()), bytes("02 57 00 A4 01 41 00 80 E4 20 00 00 10 27 00 00"))
    }

    func testEverythingMissingExample() {
        XCTAssertEqual(telos(nil), bytes("02 FF FF FF FF FF 00 80 FF FF FF FF 10 27 00 00"))
    }

    func testLengths() {
        XCTAssertEqual(clock(date(today)).count, 3)
        XCTAssertEqual(telos(snapshot()).count, 16)
        XCTAssertEqual(telos(nil).count, 16)
    }

    // MARK: - Only today's figures

    func testAnythingButTodaysLevelIsMissing() {
        XCTAssertEqual(Array(telos(snapshot(levelDay: yesterday))[1...2]), missing16, "yesterday's level")
        XCTAssertEqual(Array(telos(snapshot(published: false))[1...2]), missing16, ".unknown")
        XCTAssertEqual(Array(telos(snapshot(level: nil, levelDay: nil))[1...2]), missing16, ".notScored")
    }

    /// Before 04:00 the app still shows the day before, so its figures still count; from 04:00 they do not.
    func testYesterdaysStepsAndEffortExpireAtFourInTheMorning() {
        let snap = snapshot(effortDay: yesterday, stepsDay: yesterday)
        let before = telos(snap, at: date(today, 3, 59))
        XCTAssertEqual(Array(before[3...5]), [0xA4, 0x01, 0x41])
        XCTAssertEqual(Array(before[8...11]), [0xE4, 0x20, 0x00, 0x00])

        let after = telos(snap, at: date(today, 4, 0))
        XCTAssertEqual(Array(after[3...5]), [0xFF, 0xFF, 0xFF])
        XCTAssertEqual(Array(after[8...11]), missing32)
    }

    func testOlderStepsAndEffortAreMissingEvenBeforeFour() {
        let result = telos(snapshot(effortDay: "2026-03-08", stepsDay: "2026-03-08"), at: date(today, 3, 0))
        XCTAssertEqual(Array(result[3...5]), [0xFF, 0xFF, 0xFF])
        XCTAssertEqual(Array(result[8...11]), missing32)
    }

    func testZeroIsAValueNotAGap() {
        let result = telos(snapshot(effort: 0, steps: 0))
        XCTAssertEqual(Array(result[3...4]), [0, 0])
        XCTAssertEqual(Array(result[8...11]), [0, 0, 0, 0])
    }

    func testAMissingTargetLeavesTheEffortAlone() {
        XCTAssertEqual(Array(telos(snapshot(target: nil))[3...5]), [0xA4, 0x01, 0xFF])
    }

    // MARK: - The effort's decimal

    func testEffortKeepsItsDecimal() {
        var snap = snapshot(effort: 38)
        snap.effortTodayExact = 38.2
        XCTAssertEqual(Array(telos(snap)[3...4]), [0x7E, 0x01])          // 382
        snap.effortTodayExact = 140.4
        XCTAssertEqual(Array(telos(snap)[3...4]), [0xE8, 0x03])          // 1000
        snap.effortTodayExact = -1
        XCTAssertEqual(Array(telos(snap)[3...4]), [0, 0])
        snap.effortTodayExact = .nan
        XCTAssertEqual(Array(telos(snap)[3...4]), [0x7C, 0x01], "falls back to the whole number")
    }

    func testTheDecimalExpiresWithItsDay() {
        var snap = snapshot(effort: 38, effortDay: "2026-03-08")
        snap.effortTodayExact = 38.2
        XCTAssertEqual(Array(telos(snap)[3...4]), missing16)
    }

    // MARK: - Limits

    func testTooLargeValuesAreClamped() {
        let result = telos(snapshot(level: 5_000, effort: 140, target: 300, steps: 123_456))
        XCTAssertEqual(Array(result[1...2]), [0xE7, 0x03])               // 999
        XCTAssertEqual(Array(result[3...4]), [0xE8, 0x03])               // 1000
        XCTAssertEqual(result[5], 100)
        XCTAssertEqual(Array(result[8...11]), [0x9F, 0x86, 0x01, 0x00])  // 99999
    }

    func testAbsurdValuesDoNotTrap() {
        XCTAssertEqual(telos(snapshot(level: Int.max, effort: Int.max, target: Int.max, steps: Int.max)).count, 16)
        XCTAssertEqual(telos(snapshot(level: Int.min, effort: Int.min, target: Int.min, steps: Int.min)).count, 16)
    }

    func testNegativeValuesBecomeZero() {
        let result = telos(snapshot(level: -3, effort: -1, target: -1, steps: -20))
        XCTAssertEqual(Array(result[1...5]), [0, 0, 0, 0, 0])
        XCTAssertEqual(Array(result[8...11]), [0, 0, 0, 0])
    }

    // MARK: - Clock

    func testClockAtTheEdgesOfTheDay() {
        XCTAssertEqual(clock(date(today, 0, 0)), [1, 0, 0])
        XCTAssertEqual(clock(date(today, 23, 59)), [1, 0x9F, 0x05])      // 1439
    }

    /// On the 23-hour and the 25-hour day, noon is still 720 — not 660 or 780.
    func testClockOnDaylightSavingDays() {
        XCTAssertEqual(clock(date("2026-03-29", 12, 0)), [1, 0xD0, 0x02])
        XCTAssertEqual(clock(date("2026-10-25", 12, 0)), [1, 0xD0, 0x02])
    }

    // MARK: - When to send

    private func reason(_ data: Data, _ confirmed: DisplayMessage.Confirmed?, at now: Date,
                        calendar: Calendar? = nil) -> DisplayMessage.SendReason? {
        DisplayMessage.sendReason(telos: data, confirmed: confirmed, now: now,
                                  calendar: calendar ?? self.calendar)
    }

    func testSendReasons() {
        let sentAt = date(today, 14, 0)
        let data = Data([1, 2, 3])
        let confirmed = DisplayMessage.Confirmed(telos: data, at: sentAt, calendar: calendar)

        XCTAssertEqual(reason(data, nil, at: sentAt), .newLink)
        XCTAssertNil(reason(data, confirmed, at: sentAt.addingTimeInterval(60)))
        XCTAssertNil(reason(data, confirmed, at: sentAt.addingTimeInterval(15 * 60 - 1)))
        XCTAssertEqual(reason(data, confirmed, at: sentAt.addingTimeInterval(15 * 60)), .repeatDue)
        XCTAssertEqual(reason(Data([9]), confirmed, at: sentAt.addingTimeInterval(1)), .changed)
    }

    func testAMovedClockSendsAgain() {
        let data = Data([1])
        let late = DisplayMessage.Confirmed(telos: data, at: date(today, 23, 59), calendar: calendar)
        XCTAssertEqual(reason(data, late, at: date("2026-03-11", 0, 1)), .clockMoved, "a new day")
        XCTAssertEqual(reason(data, late, at: date(today, 20, 0)), .clockMoved, "the clock was set back")

        var london = calendar
        london.timeZone = TimeZone(identifier: "Europe/London")!
        let noon = DisplayMessage.Confirmed(telos: data, at: date(today, 12, 0), calendar: calendar)
        XCTAssertEqual(reason(data, noon, at: date(today, 12, 1), calendar: london), .clockMoved, "a new zone")

        // 01:59 CET to 03:01 CEST, two minutes apart.
        let beforeJump = date("2026-03-29", 1, 59)
        let spring = DisplayMessage.Confirmed(telos: data, at: beforeJump, calendar: calendar)
        XCTAssertEqual(reason(data, spring, at: beforeJump.addingTimeInterval(120)), .clockMoved, "summer time")
    }

    func testReconnectBacksOffOnlyAfterRepeatedShortLinks() {
        XCTAssertEqual(DisplayMessage.reconnectDelay(shortLinksInARow: 0), 0)
        XCTAssertEqual(DisplayMessage.reconnectDelay(shortLinksInARow: 1), 0)
        let delays = (1...8).map { DisplayMessage.reconnectDelay(shortLinksInARow: $0) }
        XCTAssertEqual(delays, delays.sorted())
        XCTAssertGreaterThan(delays[1], 0)
    }
}

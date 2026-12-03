import XCTest
@testable import StrandDesign

/// The drinking plan: which window it is, what counts in it, and how it is written.
final class WaterPlanTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()

    private func at(_ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: hour, minute: minute))!
    }

    func testTheWindowsFollowEachOtherAndAddUpToFourLitres() {
        for (a, b) in zip(WaterPlan.slots, WaterPlan.slots.dropFirst()) {
            XCTAssertEqual(a.endMinute, b.startMinute)
        }
        XCTAssertEqual(WaterPlan.slots.last?.endMinute, WaterPlan.minutesPerDay)
        XCTAssertEqual(WaterPlan.dayTargetMl, 4_000)
    }

    func testTheWindowChangesExactlyOnItsMinute() {
        XCTAssertEqual(WaterPlan.index(at: at(6, 59), calendar: calendar), 0)
        XCTAssertEqual(WaterPlan.index(at: at(7, 0), calendar: calendar), 1)
        XCTAssertEqual(WaterPlan.index(at: at(11, 59), calendar: calendar), 1)
        XCTAssertEqual(WaterPlan.index(at: at(12, 0), calendar: calendar), 2)
        XCTAssertEqual(WaterPlan.index(at: at(18, 29), calendar: calendar), 4)
        XCTAssertEqual(WaterPlan.index(at: at(23, 59), calendar: calendar), 5)
    }

    func testBeforeTheFirstWindowItIsShownButNothingCountsYet() {
        XCTAssertEqual(WaterPlan.index(at: at(3, 0), calendar: calendar), 0)
        XCTAssertNil(WaterPlan.countingIndex(at: at(3, 0), calendar: calendar))
    }

    func testEachDrinkCountsInItsOwnWindow() {
        let totals = WaterPlan.totals([(at(3, 0), 250), (at(6, 40), 500), (at(8, 0), 250), (at(11, 59), 250),
                                       (at(12, 0), 250), (at(20, 0), 100)], calendar: calendar)
        XCTAssertEqual(totals, [500, 500, 250, 0, 0, 100])
    }

    func testTheWidgetRedrawsAtEveryWindowStillAhead() {
        XCTAssertEqual(WaterPlan.upcomingStarts(after: at(13, 0), calendar: calendar),
                       [at(15, 0), at(18, 0), at(18, 30)])
        XCTAssertEqual(WaterPlan.upcomingStarts(after: at(19, 0), calendar: calendar), [])
    }

    func testTheText() {
        let german = Locale(identifier: "de_DE")
        XCTAssertEqual(WaterPlan.slots[1].label, "7:00–12:00")
        XCTAssertEqual(WaterPlan.slots[5].label, "ab 18:30")
        XCTAssertEqual(WaterPlan.progress(500, of: WaterPlan.slots[1], locale: german), "0,50 / 1,25 L")
        XCTAssertEqual(WaterPlan.progress(100, of: WaterPlan.slots[5], locale: german), "0,10 / max. 0,20 L")
        XCTAssertEqual(WaterPlan.fraction(2_000, of: WaterPlan.slots[0]), 1)
    }
}

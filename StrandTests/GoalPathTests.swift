import XCTest
import StrandAnalytics
@testable import Strand

/// The chart behind every goal: the axis ends at the goal, and the distance is signed.
final class GoalPathTests: XCTestCase {

    private func path(target: Double, date: String, now: Double?) -> GoalPath {
        GoalPath(history: [WeeklyValue(weekStart: "2026-11-16", value: 60, readings: 7),
                           WeeklyValue(weekStart: "2026-11-09", value: 58, readings: 7)],
                 currentWeek: "2026-11-30", now: now, target: target, targetDate: date, today: "2026-11-30")
    }

    func testTheAxisRunsFromTheOldestValueToTheGoal() {
        let p = path(target: 70, date: "2027-02-08", now: 62)
        // Today is this week's Monday; each weekly median sits in the middle of its week.
        let mid = 3.0 / 7.0
        XCTAssertEqual(p.points.map { Double($0.x) }, [-3 + mid, -2 + mid], "oldest first")
        XCTAssertEqual(p.shift, mid, accuracy: 1e-9)
        XCTAssertEqual(p.xRange.lowerBound, -3 + mid, accuracy: 1e-9)
        XCTAssertEqual(p.xRange.upperBound, 10, accuracy: 1e-9)
    }

    func testDailyValuesSitOnTheSameAxisCountedFromToday() {
        let p = GoalPath(history: [WeeklyValue(weekStart: "2026-11-23", value: 60, readings: 7)],
                         daily: [DatedValue(day: "2026-12-02", value: 64), DatedValue(day: "2026-11-23", value: 59),
                                 DatedValue(day: "2026-12-05", value: 70), DatedValue(day: "2026-11-01", value: 40)],
                         currentWeek: "2026-11-30", now: 64, target: 70, targetDate: "2027-01-04", today: "2026-12-02")
        // Wednesday: this Monday is two days back, so a week's middle lies one day after its Monday minus two.
        XCTAssertEqual(p.shift, (-2.0 + 3.0) / 7.0, accuracy: 1e-9)
        // Today is 0, the first week's Monday is the earliest day kept; future and older days are dropped.
        XCTAssertEqual(p.daily.map { Double($0.x) }, [-9.0 / 7.0, 0], "oldest first, from the first week's Monday")
        XCTAssertEqual(p.daily.map { Double($0.y) }, [59, 64])
    }

    func testTheDistanceIsSignedAndAbsentWithoutAReading() {
        XCTAssertEqual(path(target: 70, date: "2027-02-08", now: 62).distance ?? 0, 8, accuracy: 1e-9)
        XCTAssertEqual(path(target: 50, date: "2027-02-08", now: 62).distance ?? 0, -12, accuracy: 1e-9)
        XCTAssertNil(path(target: 50, date: "2027-02-08", now: nil).distance)
    }

    func testAPassedDateNeverRunsTheAxisBackwards() {
        let p = path(target: 70, date: "2026-10-01", now: 62)
        XCTAssertEqual(p.targetWeeks, 0)
        XCTAssertEqual(p.xRange.upperBound, 1)
    }
}

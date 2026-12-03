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
        XCTAssertEqual(p.points.map { Double($0.x) }, [-3, -2], "oldest first")
        XCTAssertEqual(p.xRange.lowerBound, -3, accuracy: 1e-9)
        XCTAssertEqual(p.xRange.upperBound, 10, accuracy: 1e-9)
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

import XCTest
@testable import Strand

/// The trend under each part of Home's pentagon: percent over a real base, points below it, nothing when unmeasured.
final class LevelPartTrendTests: XCTestCase {

    func testPercentAgainstTheWeekBefore() {
        XCTAssertEqual(LevelPartTrend.change(now: 30, before: 60), .percent(-50))
        XCTAssertEqual(LevelPartTrend.change(now: 120, before: 100), .percent(20))
        XCTAssertEqual(LevelPartTrend.change(now: 50, before: 50), .percent(0))
        XCTAssertEqual(LevelPartTrend.change(now: 30, before: 60)?.text, "50 %")
    }

    func testALowOrNegativeBaseGivesPointsNotAnExplodingPercentage() {
        XCTAssertEqual(LevelPartTrend.change(now: 40, before: 10), .points(30))
        XCTAssertEqual(LevelPartTrend.change(now: 10, before: -4), .points(14))
        XCTAssertEqual(LevelPartTrend.change(now: 40, before: 10)?.text, "30 P")
        XCTAssertEqual(LevelPartTrend.change(now: 30, before: LevelPartTrend.percentBase), .percent(50))
    }

    func testAnUnmeasuredSideHasNoTrend() {
        XCTAssertNil(LevelPartTrend.change(now: nil, before: 40))
        XCTAssertNil(LevelPartTrend.change(now: 40, before: nil))
        XCTAssertNil(LevelPartTrend.change(now: .nan, before: 40))
    }
}

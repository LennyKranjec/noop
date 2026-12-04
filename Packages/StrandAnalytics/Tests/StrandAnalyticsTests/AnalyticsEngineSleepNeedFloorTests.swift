import XCTest
@testable import StrandAnalytics
import WhoopProtocol
import WhoopStore

/// Public `analyzeDay` contract for degenerate sleep-need inputs. The mirrored Android test uses the
/// same provided 30-second light-sleep session and asserts the same rounded Rest projection.
final class AnalyticsEngineSleepNeedFloorTests: XCTestCase {
    private let profile = UserProfile(weightKg: 75, heightCm: 178, age: 30, sex: "male")
    private let day = "2025-06-10"
    private let sessionStart = 1_749_517_200

    private func rest(sleepNeedHours: Double) throws -> Double {
        let provided = SleepSession(
            start: sessionStart,
            end: sessionStart + 30,
            efficiency: 1,
            stages: [StageSegment(start: sessionStart, end: sessionStart + 30, stage: "light")],
            restingHR: nil,
            avgHRV: nil)

        return try XCTUnwrap(AnalyticsEngine.analyzeDay(
            day: day,
            profile: profile,
            sleepNeedHours: sleepNeedHours,
            providedSleep: [provided]
        ).restScore)
    }

    /// The session is 30 s of LIGHT sleep, so it is unstaged (no deep, no REM) and the day carries no
    /// regularity signal: the quality is the efficiency alone (1.0), and since 2026-12 the hours decide
    /// Rest (`duration × (0.75 + 0.25 × quality)`), so the literal is the duration ratio itself: 30 s
    /// against 0.1 h is 8.33. The BOUNDARY this test exists for is unchanged: every need at or below the
    /// 0.1 h floor lands on one value, and 0.101 h is the first to differ.
    func testSleepNeedUsesPointOneHourFloorAtAndAcrossBoundary() throws {
        let cases: [(need: Double, expectedRest: Double)] = [
            (-1.0, 8.33),
            (0.0, 8.33),
            (0.099, 8.33),
            (0.1, 8.33),
            (0.101, 8.25),
        ]

        let actual = try cases.map { try rest(sleepNeedHours: $0.need) }
        XCTAssertEqual(actual, cases.map(\.expectedRest))
    }
}

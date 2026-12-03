import XCTest
@testable import StrandAnalytics

final class TreadmillTestTests: XCTestCase {

    func testTheCostRisesWithTheIncline() throws {
        // 6 km/h = 100 m/min: 3.5 + 10 flat, and 1.8 × 100 × 0.10 = 18 more at 10 %.
        XCTAssertEqual(try XCTUnwrap(TreadmillTest.cost(speedKmh: 6, gradePercent: 0)), 13.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(TreadmillTest.cost(speedKmh: 6, gradePercent: 10)), 31.5, accuracy: 1e-9)
        XCTAssertNil(TreadmillTest.cost(speedKmh: 12, gradePercent: 0), "running is not a walk")
    }

    func testOneStageExtrapolatesThroughTheReserve() throws {
        // Rest 60, max 200: 130 bpm is half the reserve. 3.5 + 28 / 0.5 = 59.5.
        let r = TreadmillTest.Reading(speedKmh: 6, gradePercent: 10, heartRate: 130)
        XCTAssertEqual(try XCTUnwrap(TreadmillTest.fromReading(r, restingHr: 60, hrMax: 200)), 59.5, accuracy: 1e-9)
        let easy = TreadmillTest.Reading(speedKmh: 6, gradePercent: 10, heartRate: 90)
        XCTAssertNil(TreadmillTest.fromReading(easy, restingHr: 60, hrMax: 200))
    }

    func testTheResultIsTheMedianAndNeedsTwoStages() throws {
        let a = TreadmillTest.Reading(speedKmh: 6, gradePercent: 10, heartRate: 130)
        let b = TreadmillTest.Reading(speedKmh: 6, gradePercent: 10, heartRate: 144)
        XCTAssertNil(TreadmillTest.result([a], restingHr: 60, hrMax: 200))
        let r = try XCTUnwrap(TreadmillTest.result([a, b], restingHr: 60, hrMax: 200))
        XCTAssertEqual(r.stages, 2)
        // 59.5 and 3.5 + 28 / 0.6.
        let expected: Double = (59.5 + 3.5 + 28.0 / 0.6) / 2
        XCTAssertEqual(r.vo2max, expected, accuracy: 1e-9)
        XCTAssertGreaterThan(r.spread, 0)
    }

    func testThePlanWarmsUpOnceAndOnlyGetsSteeper() {
        XCTAssertEqual(TreadmillTest.plan.filter(\.isWarmup).count, 1)
        let grades = TreadmillTest.plan.map(\.gradePercent)
        XCTAssertEqual(grades, grades.sorted())
        for s in TreadmillTest.plan {
            XCTAssertNotNil(TreadmillTest.cost(speedKmh: s.speedKmh, gradePercent: s.gradePercent))
            XCTAssertGreaterThan(s.seconds, TreadmillTest.readingSeconds)
        }
        XCTAssertEqual(TreadmillTest.ceiling(hrMax: 200), 170, accuracy: 1e-9)
    }

    func testTheBodyModelNeedsNoWaist() throws {
        // Jackson 1990: 56.363 + 1.921 × 6 − 0.381 × 30 − 0.754 × BMI + 10.987.
        let v = try XCTUnwrap(VO2MaxEstimator.bodyModel(age: 30, sex: "male", weightKg: 80, heightCm: 180,
                                                        hardMinutesPerWeek: 90, activeMinutesPerWeek: 200))
        let bmi: Double = 80 / (1.8 * 1.8)
        let terms: [Double] = [56.363, 1.921 * 6, -0.381 * 30, -0.754 * bmi, 10.987]
        XCTAssertEqual(v, terms.reduce(0, +), accuracy: 1e-9)
        XCTAssertNil(VO2MaxEstimator.bodyModel(age: 0, sex: "male", weightKg: 80, heightCm: 180,
                                               hardMinutesPerWeek: 0, activeMinutesPerWeek: 0))
    }

    func testAnInclineRaisesAWalksEstimate() throws {
        func walk(_ grade: Double) -> VO2MaxEstimator.Session {
            VO2MaxEstimator.Session(start: Date(timeIntervalSince1970: 1_790_000_000), durationS: 1200,
                                    distanceM: 1800, avgHr: 130, gradePercent: grade)
        }
        // Flat, 90 m/min costs 12.5: 3.5 + 9 / 0.5 = 21.5.
        let flat = try XCTUnwrap(VO2MaxEstimator.fromSession(walk(0), restingHr: 60, hrMax: 200))
        let steep = try XCTUnwrap(VO2MaxEstimator.fromSession(walk(8), restingHr: 60, hrMax: 200))
        XCTAssertEqual(flat, 21.5, accuracy: 1e-9)
        XCTAssertGreaterThan(steep, flat)
    }
}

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

    func testThePlanIsFixed() {
        let plan = TreadmillTest.plan
        XCTAssertEqual(plan.count, 8)
        XCTAssertEqual(plan.first?.kind, .warmup)
        XCTAssertEqual(plan.last?.kind, .cooldown)
        XCTAssertEqual(plan.filter(\.isWork).count, TreadmillTest.workStageCount)
        XCTAssertEqual(TreadmillTest.workStageCount, 6)
        XCTAssertEqual(TreadmillTest.totalSeconds(), 25 * 60)
        let work = plan.filter(\.isWork)
        XCTAssertEqual(work.map(\.gradePercent), [2, 4, 6, 8, 10, 12])
        XCTAssertTrue(work.allSatisfy { $0.speedKmh == 5.5 && $0.seconds == 180 })
        XCTAssertEqual(plan[0].speedKmh, 4.5)
        XCTAssertEqual(plan[0].seconds, 240)
        XCTAssertEqual(plan[7].speedKmh, 4.0)
        XCTAssertEqual(plan[7].seconds, 180)
        XCTAssertEqual(plan[7].gradePercent, 0)
        for s in plan {
            XCTAssertNotNil(TreadmillTest.cost(speedKmh: s.speedKmh, gradePercent: s.gradePercent))
            XCTAssertGreaterThan(s.seconds, TreadmillTest.readingSeconds)
        }
        XCTAssertEqual(TreadmillTest.ceiling(hrMax: 200), 170, accuracy: 1e-9)
    }

    func testAFloorLiftsOnlyWarmUpAndCoolDown() {
        let plan = TreadmillTest.planned(lowestGrade: 1)
        XCTAssertEqual(plan.first?.gradePercent, 1)
        XCTAssertEqual(plan.last?.gradePercent, 1)
        XCTAssertEqual(plan.filter(\.isWork).map(\.gradePercent), TreadmillTest.workGrades)
        XCTAssertEqual(TreadmillTest.totalSeconds(plan), 1500)
    }

    func testUnitConversions() {
        // 5 on a percent treadmill is 5 m per 100 m, not 50 %.
        XCTAssertEqual(TreadmillTest.degrees(fromGradePercent: 5), 2.8624, accuracy: 1e-3)
        XCTAssertEqual(TreadmillTest.degrees(fromGradePercent: 100), 45, accuracy: 1e-9)
        XCTAssertEqual(TreadmillTest.gradePercent(fromDegrees: TreadmillTest.degrees(fromGradePercent: 6)), 6,
                       accuracy: 1e-9)
        XCTAssertEqual(TreadmillTest.mph(fromKmh: 1.609344), 1, accuracy: 1e-12)
        XCTAssertEqual(TreadmillTest.mph(fromKmh: 5.5), 3.4175, accuracy: 1e-3)
        XCTAssertEqual(TreadmillTest.kmh(fromMph: TreadmillTest.mph(fromKmh: 4.5)), 4.5, accuracy: 1e-12)
    }

    func testTheFullPlanWalksTwoPointOneFiveKilometres() {
        // 4.5 km/h × 4 min + 5.5 × 18 min + 4.0 × 3 min = 300 + 1650 + 200 m.
        let legs = TreadmillTest.plan.map { (speedKmh: $0.speedKmh, seconds: Double($0.seconds)) }
        XCTAssertEqual(TreadmillTest.distanceMeters(legs), 2150, accuracy: 1e-6)
        XCTAssertEqual(TreadmillTest.distanceMeters([]), 0)
    }

    func testStagesCompareAtTheSameWorkloadOnly() throws {
        let before = [TreadmillTest.StageHeart(stage: 1, speedKmh: 5.5, gradePercent: 2, heartRate: 110),
                      TreadmillTest.StageHeart(stage: 2, speedKmh: 5.5, gradePercent: 4, heartRate: 120)]
        let now = [TreadmillTest.StageHeart(stage: 1, speedKmh: 5.5, gradePercent: 2, heartRate: 106),
                   TreadmillTest.StageHeart(stage: 2, speedKmh: 5.0, gradePercent: 4, heartRate: 115)]
        let c = TreadmillTest.compare(now, with: before)
        XCTAssertEqual(c.count, 2)
        XCTAssertEqual(try XCTUnwrap(c[0].delta), -4, accuracy: 1e-9)
        XCTAssertNil(c[1].before, "a changed speed is not the same work")
        XCTAssertEqual(try XCTUnwrap(TreadmillTest.meanChange(c)), -4, accuracy: 1e-9)
        XCTAssertNil(TreadmillTest.meanChange([]))
    }

    func testTheLogRoundTrips() throws {
        let log = TreadmillTest.Log(at: Date(timeIntervalSince1970: 1_790_000_000), vo2max: 42.5, spread: 1.2,
                                    stages: [TreadmillTest.StageHeart(stage: 3, speedKmh: 5.5, gradePercent: 6,
                                                                      heartRate: 128.5)])
        let data = try JSONEncoder().encode([log])
        XCTAssertEqual(try JSONDecoder().decode([TreadmillTest.Log].self, from: data), [log])
    }

    private func makeLog(week: Int, vo2: Double?, spread: Double? = nil,
                     _ stages: [TreadmillTest.StageHeart]) -> TreadmillTest.Log {
        TreadmillTest.Log(at: Date(timeIntervalSince1970: 1_790_000_000 + Double(week) * 604_800), vo2max: vo2,
                          spread: spread, stages: stages)
    }

    private func heart(_ stage: Int, _ grade: Double, _ hr: Double, speed: Double = 5.5) -> TreadmillTest.StageHeart {
        TreadmillTest.StageHeart(stage: stage, speedKmh: speed, gradePercent: grade, heartRate: hr)
    }

    func testTheVO2CourseIsOldestFirstAndSkipsTestsWithoutOne() {
        let logs = [makeLog(week: 2, vo2: 44, spread: 1.5, [heart(1, 2, 110)]),
                    makeLog(week: 0, vo2: 42, [heart(1, 2, 114)]),
                    makeLog(week: 1, vo2: nil, [heart(1, 2, 112)])]
        let course = TreadmillTest.vo2Course(logs)
        XCTAssertEqual(course.map(\.vo2max), [42, 44])
        XCTAssertNil(course[0].spread)
        XCTAssertEqual(course[1].spread, 1.5)
    }

    func testStageSeriesGroupBySpeedAndIncline() throws {
        let logs = [makeLog(week: 0, vo2: 40, [heart(1, 2, 120), heart(2, 4, 130)]),
                    makeLog(week: 1, vo2: 41, [heart(1, 2, 118), heart(2, 4, 128, speed: 5.0)]),
                    makeLog(week: 2, vo2: 42, [heart(1, 2, 115), heart(2, 4, 126)])]
        let series = TreadmillTest.stageSeries(logs)
        XCTAssertEqual(series.count, 3, "5.0 km/h at 4 % is a different workload")
        let flat = try XCTUnwrap(series.first { $0.gradePercent == 2 })
        XCTAssertEqual(flat.points.map(\.heartRate), [120, 118, 115])
        XCTAssertEqual(try XCTUnwrap(flat.change), -5, accuracy: 1e-9)
        let four = try XCTUnwrap(series.first { $0.gradePercent == 4 && $0.speedKmh == 5.5 })
        XCTAssertEqual(four.points.count, 2)
        XCTAssertEqual(try XCTUnwrap(four.change), -4, accuracy: 1e-9)
        let slow = try XCTUnwrap(series.first { $0.speedKmh == 5.0 })
        XCTAssertNil(slow.change, "one test is no trend")
        XCTAssertEqual(series.map(\.gradePercent), [2, 4, 4])
    }

    func testProgressSinceTheFirstAndOverTheLastTests() throws {
        // VO₂max 40 … 45, stage 1 heart rate 130 … 125, one per week.
        let logs = (0..<6).map { w in makeLog(week: w, vo2: 40 + Double(w), [heart(1, 2, 130 - Double(w))]) }
        let p = TreadmillTest.progress(logs, recent: 4)
        XCTAssertEqual(p.tests, 6)
        XCTAssertEqual(try XCTUnwrap(p.vo2SinceFirst), 5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(p.heartSinceFirst), -5, accuracy: 1e-9)
        // The last four: week 2 against week 5.
        XCTAssertEqual(try XCTUnwrap(p.vo2Recent), 3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(p.heartRecent), -3, accuracy: 1e-9)
        let few = TreadmillTest.progress(Array(logs.prefix(3)), recent: 4)
        XCTAssertNil(few.vo2Recent, "the window already starts at the first test")
        XCTAssertNil(few.heartRecent)
        XCTAssertNil(TreadmillTest.progress(Array(logs.prefix(1))).vo2SinceFirst)
    }

    func testSaturdayRemindersSkipATestedWeek() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        // Wednesday 2026-12-02 12:00 UTC.
        let wednesday = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 12)))
        let all = TreadmillTest.reminderDates(now: wednesday, lastTest: nil, weeks: 3, calendar: cal)
        XCTAssertEqual(all.count, 3)
        let first = try XCTUnwrap(all.first)
        XCTAssertEqual(cal.component(.weekday, from: first), 7)
        XCTAssertEqual(cal.component(.day, from: first), 5)
        XCTAssertEqual(cal.component(.hour, from: first), 9)
        XCTAssertEqual(all[1].timeIntervalSince(all[0]), 7 * 86_400, accuracy: 1)
        // Tested on Monday: this Saturday stays quiet, the next ones remind.
        let monday = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 18)))
        let rest = TreadmillTest.reminderDates(now: wednesday, lastTest: monday, weeks: 3, calendar: cal)
        XCTAssertEqual(rest.count, 2)
        XCTAssertEqual(rest.first, all[1])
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

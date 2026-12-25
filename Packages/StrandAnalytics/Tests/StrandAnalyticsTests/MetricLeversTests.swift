import XCTest
@testable import StrandAnalytics

/// The levers at the top of the screen are ranked metric by metric and follow the readings.
final class MetricLeversTests: XCTestCase {

    /// 50 = 50, 100 = 100, for every metric; lower-is-better ones are mirrored by the scorer.
    private let baselines = Dictionary(uniqueKeysWithValues: LevelMetric.allCases.map {
        ($0, Baseline(mean: 50, sd: 25, min: 0, max: 100))
    })

    private func inputs(hrv: Double = 90, rhr: Double = 10, regularity: Double = 10, load: Double = 90) -> LevelInputs {
        LevelInputs(restorativeMin: 90, regularityMin: regularity, sleepDurationRatio: 90, hrv: hrv, rhr: rhr,
                    vo2max: 90, respRate: 10, strengthIndex: 90, chronicLoad: load, cardioLoad: 90, daytimeRmssd: 90)
    }

    private func top(_ i: LevelInputs) -> LevelDriver? {
        LevelDrivers.metricLevers(inputs: i, baselines: baselines).first?.driver
    }

    func testTheTopLeverFollowsTheReadingThatFell() {
        XCTAssertEqual(top(inputs(hrv: 20)), .hrv)
        XCTAssertEqual(top(inputs(rhr: 80)), .rhr)
        XCTAssertEqual(top(inputs(regularity: 95)), .sleepRegularity)
        XCTAssertEqual(top(inputs(load: 10)), .trainingLoad)
    }

    func testTheLeversOfAPartAddUpToItsHeadroom() throws {
        let i = inputs(hrv: 40, rhr: 60)
        let part = try XCTUnwrap(LevelEngine.compute(inputs: i, baselines: baselines)?
            .components.first { $0.part == .heart })
        let sum = LevelDrivers.metricLevers(inputs: i, baselines: baselines)
            .filter { $0.part == .heart }.reduce(0) { $0 + $1.headroom }
        XCTAssertEqual(sum, part.headroom, accuracy: 1e-9)
    }

    func testAMetricAtOrPastItsOwnHundredIsNotALever() {
        let levers = LevelDrivers.metricLevers(inputs: inputs(hrv: 130), baselines: baselines)
        XCTAssertFalse(levers.contains { $0.driver == .hrv })
        XCTAssertEqual(levers.map(\.headroom), levers.map(\.headroom).sorted(by: >))
    }

    func testNoLevelMeansNoLevers() {
        XCTAssertTrue(LevelDrivers.metricLevers(inputs: LevelInputs(), baselines: baselines).isEmpty)
    }
}

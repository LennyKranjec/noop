import XCTest
@testable import StrandAnalytics

/// Charge has to survive the end of a WHOOP connection: the nights the cloud delivered stay in the baseline.
/// Synthetic figures.
final class ChargeHistoryBackfillTests: XCTestCase {

    private func day(_ n: Int) -> String { String(format: "2026-01-%02d", n) }

    private func charge(_ history: [String: Double?], rhr: [String: Double?], on day: String) -> Double? {
        let hrvKeys = history.keys.sorted(), rhrKeys = rhr.keys.sorted()
        let hrvBase = Baselines.foldHistoryAsOf(hrvKeys.map { history[$0]! }, dayKeys: hrvKeys,
                                                cfg: Baselines.hrvCfg, baselineEpoch: 0, asOf: [day])[day]!
        let rhrBase = Baselines.foldHistoryAsOf(rhrKeys.map { rhr[$0]! }, dayKeys: rhrKeys,
                                                cfg: Baselines.restingHRCfg, baselineEpoch: 0, asOf: [day])[day]!
        return RecoveryScorer.recovery(hrv: 60, rhr: 55, resp: nil, hrvBaseline: hrvBase, rhrBaseline: rhrBase,
                                       respBaseline: nil, sleepPerf: 0.8)
    }

    func testAMeasuredNightScoresOnceTheCloudNightsAreInTheHistory() {
        // Two own nights, the rest came from WHOOP's cloud.
        var hrv: [String: Double?] = [day(20): 58, day(21): 60]
        var rhr: [String: Double?] = [day(20): 56, day(21): 55]
        XCTAssertNil(charge(hrv, rhr: rhr, on: day(21)), "one earlier night is no baseline")

        Baselines.backfill(&hrv, with: (1...19).map { (day: day($0), value: Double(55 + $0 % 7)) })
        Baselines.backfill(&rhr, with: (1...19).map { (day: day($0), value: Double(53 + $0 % 4)) })
        let score = charge(hrv, rhr: rhr, on: day(21))
        XCTAssertNotNil(score)
        XCTAssertGreaterThan(score ?? 0, 0)
    }

    func testAnOwnReadingIsNeverOverwritten() {
        var history: [String: Double?] = [day(1): 60]
        Baselines.backfill(&history, with: [(day: day(1), value: 90)])
        XCTAssertEqual(history[day(1)]!, 60)
    }

    func testAnEmptyNightIsFilledAndAValuelessOneIsNotAdded() {
        var history: [String: Double?] = [:]
        history.updateValue(nil, forKey: day(1))
        Baselines.backfill(&history, with: [(day: day(1), value: 70), (day: day(2), value: nil)])
        XCTAssertEqual(history[day(1)]!, 70)
        XCTAssertNil(history.index(forKey: day(2)), "a night without a value must not age the baseline")
    }
}

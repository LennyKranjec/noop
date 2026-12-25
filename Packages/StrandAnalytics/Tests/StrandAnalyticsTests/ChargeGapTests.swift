import XCTest
@testable import StrandAnalytics

/// Every way a night can end without a Charge has its own name, in the order the scorer needs its inputs.
final class ChargeGapTests: XCTestCase {

    private func baseline(_ nights: [Double?]) -> BaselineState {
        Baselines.foldHistory(nights, cfg: Baselines.hrvCfg)
    }

    private var formed: BaselineState { baseline(Array(repeating: 60, count: 10)) }

    private func gap(night: Bool = true, hrv: Double? = 60, rhr: Int? = 55, overCounted: Bool = false,
                     baseline: BaselineState? = nil) -> ChargeGap {
        ChargeGap.resolve(hasNight: night, avgHrv: hrv, restingHr: rhr, beatsOverCounted: overCounted,
                          hrvBaseline: baseline ?? formed)
    }

    func testNoNightComesFirst() {
        XCTAssertEqual(gap(night: false, hrv: nil, rhr: nil, overCounted: true), .noNight)
    }

    func testWithheldHRVIsNotTheSameAsNoHRV() {
        XCTAssertEqual(gap(hrv: nil, overCounted: true), .hrvWithheld)
        XCTAssertEqual(gap(hrv: nil, overCounted: false), .noHRV)
    }

    /// The flag alone says nothing when the night did get its HRV.
    func testTheFlagIsIgnoredWhenHRVIsThere() {
        XCTAssertEqual(gap(overCounted: true), .notScoredYet)
    }

    func testMissingRestingHeartRate() {
        XCTAssertEqual(gap(rhr: nil), .noRestingHR)
    }

    func testBaselineFormingCountsOnlyNightsWithHRV() {
        XCTAssertEqual(gap(baseline: baseline([60, nil, 61, nil])),
                       .baselineForming(nights: 2, needed: Baselines.minNightsSeed))
        XCTAssertEqual(gap(baseline: baseline([])),
                       .baselineForming(nights: 0, needed: Baselines.minNightsSeed))
    }

    func testStaleAfterTheLimitAndBackAfterOneNight() {
        let nights: [Double?] = Array(repeating: 60, count: 10)
        let stale = nights + Array(repeating: nil, count: Baselines.staleDays + 1)
        XCTAssertEqual(gap(baseline: baseline(stale)), .baselineStale)
        XCTAssertEqual(gap(baseline: baseline(nights + Array(repeating: nil, count: Baselines.staleDays))),
                       .notScoredYet)
        XCTAssertEqual(gap(baseline: baseline(stale + [60])), .notScoredYet)
    }

    /// The gap and the scorer must agree: a named gap means the scorer answers nil, and the reverse.
    func testAgreesWithTheScorer() {
        let states = [baseline([]), baseline([60, 61]), formed,
                      baseline(Array(repeating: 60, count: 10) + Array(repeating: nil, count: Baselines.staleDays + 1))]
        for state in states {
            let scored = RecoveryScorer.recovery(hrv: 60, rhr: 55, resp: nil, hrvBaseline: state,
                                                 rhrBaseline: nil, respBaseline: nil, sleepPerf: nil)
            XCTAssertEqual(scored != nil, gap(baseline: state) == .notScoredYet)
        }
    }
}

import XCTest
@testable import StrandAnalytics
import WhoopStore

final class ReadinessEngineTests: XCTestCase {

    private func d(_ i: Int, hrv: Double?, rhr: Int?, strain: Double?, resp: Double? = nil) -> DailyMetric {
        DailyMetric(day: String(format: "2024-03-%02d", i), totalSleepMin: nil, efficiency: nil,
                    deepMin: nil, remMin: nil, lightMin: nil, disturbances: nil, restingHr: rhr,
                    avgHrv: hrv, recovery: nil, strain: strain, exerciseCount: nil,
                    spo2Pct: nil, skinTempDevC: nil, respRateBpm: resp)
    }

    /// 28 baseline days with gentle variation (so SD > 0), then `today` as day 29.
    private func baseline(todayHrv: Double?, todayRhr: Int?, todayStrain: Double?,
                          todayResp: Double? = nil, baseStrain: Double = 10) -> [DailyMetric] {
        var days: [DailyMetric] = []
        for i in 1...28 {
            days.append(d(i, hrv: i % 2 == 0 ? 62 : 58, rhr: i % 2 == 0 ? 54 : 50,
                          strain: baseStrain, resp: i % 2 == 0 ? 14.5 : 13.5))
        }
        days.append(d(29, hrv: todayHrv, rhr: todayRhr, strain: todayStrain, resp: todayResp))
        return days
    }

    func testInsufficientWhenEmpty() {
        XCTAssertEqual(ReadinessEngine.evaluate(days: []).level, .insufficient)
    }

    func testPrimedWhenSignalsAligned() {
        // Today: HRV well above baseline, resting HR below, load steady.
        let r = ReadinessEngine.evaluate(days: baseline(todayHrv: 72, todayRhr: 46, todayStrain: 10))
        XCTAssertEqual(r.level, .primed)
        XCTAssertEqual(r.signals.first { $0.key == "hrv" }?.flag, .good)
        XCTAssertEqual(r.signals.first { $0.key == "rhr" }?.flag, .good)
        XCTAssertEqual(r.signals.first { $0.key == "acwr" }?.flag, .good)
        XCTAssertEqual(r.signals.first { $0.key == "hrv" }?.evidence, "72 vs 60 ms")
        XCTAssertEqual(r.signals.first { $0.key == "rhr" }?.evidence, "46 vs 52 bpm")
        XCTAssertEqual(r.signals.first { $0.key == "acwr" }?.evidence, "7d 10.0 / 28d 10.0")
    }

    func testRundownWhenTwoRecoverySignalsDown() {
        // Today: HRV suppressed AND resting HR elevated → two "bad" recovery signals.
        let r = ReadinessEngine.evaluate(days: baseline(todayHrv: 50, todayRhr: 60, todayStrain: 10))
        XCTAssertEqual(r.level, .rundown)
    }

    func testAcwrSpikeStrains() {
        // Recovery signals neutral, but acute load spikes above chronic.
        var days: [DailyMetric] = []
        for i in 1...21 { days.append(d(i, hrv: 60, rhr: 52, strain: 5)) }
        for i in 22...28 { days.append(d(i, hrv: 60, rhr: 52, strain: 15)) }
        days.append(d(29, hrv: 60, rhr: 52, strain: 15))
        let r = ReadinessEngine.evaluate(days: days)
        XCTAssertEqual(r.signals.first { $0.key == "acwr" }?.flag, .bad)
        XCTAssertEqual(r.level, .strained)
        XCTAssertNotNil(r.acwr)
        XCTAssertGreaterThan(r.acwr!, 1.5)
    }

    func testRespRateRiseFlags() {
        // Today resp rate well above baseline (~14) → illness-ish watch/bad signal present.
        let r = ReadinessEngine.evaluate(days: baseline(todayHrv: 60, todayRhr: 52, todayStrain: 10, todayResp: 18))
        XCTAssertTrue(r.signals.contains { $0.key == "respRate" })
        XCTAssertEqual(r.signals.first { $0.key == "respRate" }?.evidence, "18.0 vs 14.0 rpm")
    }

    func testExplicitTodayWithoutMatchingRowIsInsufficient() {
        // Stale historical import: newest row is 2024-03-29, but the device's real calendar day is later.
        // An explicit `today` with no matching row must read INSUFFICIENT — NOT synthesize off the newest
        // stored (stale) row (issue #23/#24).
        let days = baseline(todayHrv: 72, todayRhr: 46, todayStrain: 10)
        XCTAssertEqual(ReadinessEngine.evaluate(days: days, today: "2026-06-08").level, .insufficient)
        // The day that IS present still computes (no regression for current data).
        XCTAssertNotEqual(ReadinessEngine.evaluate(days: days, today: "2024-03-29").level, .insufficient)
        // The legacy no-`today` path is unchanged — still falls back to the most recent row.
        XCTAssertNotEqual(ReadinessEngine.evaluate(days: days).level, .insufficient)
    }

    func testStatsHelpers() {
        XCTAssertEqual(ReadinessEngine.mean([2, 4, 6]), 4)
        XCTAssertEqual(ReadinessEngine.sampleSD([2, 4, 6])!, 2.0, accuracy: 0.0001)
        XCTAssertNil(ReadinessEngine.sampleSD([5]))
        XCTAssertNil(ReadinessEngine.mean([]))
    }

    func testAcwrForPastDayIgnoresLaterRows() {
        // Steady 10 through day 28, then a hard week. Read as of day 28 the load is steady: the later
        // rows belong to another week and must not leak into its 7- and 28-day windows.
        var days: [DailyMetric] = []
        for i in 1...28 { days.append(d(i, hrv: 60, rhr: 52, strain: 10)) }
        for i in 29...31 { days.append(d(i, hrv: 60, rhr: 52, strain: 40)) }
        let r = ReadinessEngine.evaluate(days: days, today: "2024-03-28")
        XCTAssertEqual(r.acwr ?? -1, 1.0, accuracy: 1e-9)
    }

    func testTodaysStaleEffortIsNotADayOfLoad() {
        // Steady 50 a day; this morning's row still reads the stale 0 before its first rescore. The
        // windows end yesterday, so the load is steady: 1.00, not 0.89.
        var days: [DailyMetric] = []
        for i in 1...28 { days.append(d(i, hrv: 60, rhr: 52, strain: 50)) }
        days.append(d(29, hrv: 60, rhr: 52, strain: 0))
        let r = ReadinessEngine.evaluate(days: days, today: "2024-03-29")
        XCTAssertEqual(r.acwr ?? -1, 1.0, accuracy: 1e-9)
        XCTAssertEqual(r.signals.first { $0.key == "acwr" }?.evidence, "7d 50.0 / 28d 50.0")
    }

    func testUnobservedDaysInsideTheWindowAreSkippedNotZeroed() {
        // Day 24 has no row and day 25 a row with no strain: both unobserved, so neither is a 0-load
        // day (zeroed, the ACWR would read 0.77). The windows are still calendar days, so the 7-day mean
        // is over the 5 observed days of 22–28, not the last 7 rows.
        var days: [DailyMetric] = []
        for i in 1...28 where i != 24 { days.append(d(i, hrv: 60, rhr: 52, strain: i == 25 ? nil : 10)) }
        days.append(d(29, hrv: 60, rhr: 52, strain: 10))
        let r = ReadinessEngine.evaluate(days: days, today: "2024-03-29")
        XCTAssertEqual(r.acwr ?? -1, 1.0, accuracy: 1e-9)

        // A week mostly off the wrist (3 observed days of 7) is too thin for an acute load.
        var thin: [DailyMetric] = []
        for i in 1...28 where i < 22 || i > 25 { thin.append(d(i, hrv: 60, rhr: 52, strain: 10)) }
        thin.append(d(29, hrv: 60, rhr: 52, strain: 10))
        XCTAssertNil(ReadinessEngine.evaluate(days: thin, today: "2024-03-29").acwr)
    }
}

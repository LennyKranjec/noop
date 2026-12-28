import Foundation
import XCTest
import WhoopProtocol
import WhoopStore
@testable import StrandAnalytics

/// A corrected night whose readings are missing in part: the missing hours are sleep of unknown stage, not light
/// sleep, and everything measured is measured over the corrected window.
final class UnmeasuredSleepTests: XCTestCase {

    private let day = "2026-07-27"
    private let profile = UserProfile(weightKg: 75, heightCm: 178, age: 30, sex: "male")
    private var midnight: Int { AnalyticsEngine.dayStartUtcSeconds(day) }

    private func hr(from: Double, to: Double, bpm: Double = 53) -> [HRSample] {
        stride(from: midnight + Int(from * 3600), to: midnight + Int(to * 3600), by: 5).map {
            HRSample(ts: $0, bpm: Int((bpm + sin(Double($0) / 700.0) * 3).rounded()))
        }
    }

    private func at(_ hour: Double) -> Int { midnight + Int(hour * 3600) }

    private func seconds(_ stages: [StageSegment], _ stage: String) -> Int {
        stages.filter { $0.stage == stage }.reduce(0) { $0 + $1.end - $1.start }
    }

    func testHoursWithoutHeartRateAreGaps() {
        let gaps = UnmeasuredSleep.gaps(start: at(-1), end: at(7), hr: hr(from: -1, to: 0))
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(Double(gaps[0].start), Double(at(0)), accuracy: 10)
        XCTAssertEqual(gaps[0].end, at(7))
        XCTAssertTrue(UnmeasuredSleep.gaps(start: at(-1), end: at(7), hr: hr(from: -1, to: 7)).isEmpty)
        // Ten minutes without a reading stay bridged, and a night without any is one gap.
        XCTAssertTrue(UnmeasuredSleep.gaps(start: at(0), end: at(2),
                                           hr: hr(from: 0, to: 1) + hr(from: 1.17, to: 2)).isEmpty)
        XCTAssertEqual(UnmeasuredSleep.gaps(start: at(0), end: at(2), hr: []).count, 1)
    }

    /// The reported case: one measured hour in a night corrected to eight.
    func testTheMissingHoursDoNotBecomeLightSleep() {
        let h = hr(from: -1, to: 0)
        let staged = SleepStagerV2.stageSession(start: at(-1), end: at(7), grav: [], hr: h, rr: [], resp: [])
        XCTAssertGreaterThan(staged.map(\.end).max() ?? 0, at(6), "the stager tiles the whole window")
        let marked = UnmeasuredSleep.marking(staged, start: at(-1), end: at(7),
                                             gaps: UnmeasuredSleep.gaps(start: at(-1), end: at(7), hr: h))
        XCTAssertEqual(Double(seconds(marked, UnmeasuredSleep.stage)), 7 * 3600, accuracy: 30)
        XCTAssertLessThanOrEqual(seconds(marked, "light"), 3630)
        XCTAssertEqual(marked.reduce(0) { $0 + $1.end - $1.start }, 8 * 3600, "still tiles the window once")
        for (a, b) in zip(marked, marked.dropFirst()) { XCTAssertEqual(a.end, b.start) }
    }

    func testAGapInsideOneStageSplitsIt() {
        let out = UnmeasuredSleep.marking([StageSegment(start: 0, end: 9000, stage: "deep")], start: 0, end: 9000,
                                          gaps: [(start: 3000, end: 6000)])
        XCTAssertEqual(out.map(\.stage), ["deep", UnmeasuredSleep.stage, "deep"])
        XCTAssertEqual(out.map(\.start), [0, 3000, 6000])
    }

    func testAWidenedWindowWithoutDataIsFilledAsSleepNotAsAwake() {
        let out = UnmeasuredSleep.filling([StageSegment(start: 1000, end: 4600, stage: "light")], start: 1000, end: 29800)
        XCTAssertEqual(out.map(\.stage), ["light", UnmeasuredSleep.stage])
        XCTAssertEqual(out.last?.end, 29800)
        XCTAssertEqual(UnmeasuredSleep.filling([], start: 5, end: 9).map(\.stage), [UnmeasuredSleep.stage])
    }

    func testTheDayCountsTheHoursAndClaimsNoStages() throws {
        let json = AnalyticsEngine.encodeStages(UnmeasuredSleep.filling(
            [StageSegment(start: 0, end: 3600, stage: "light")], start: 0, end: 28_800))
        let r = try XCTUnwrap(SleepStageTotals.dailyAggregateHonoringEdits(
            detected: [(startTs: 0, stagesJSON: "[{\"start\":0,\"end\":3600,\"stage\":\"light\"}]")],
            edited: [0: json], onsetByStart: [0: 0]))
        XCTAssertTrue(r.editApplied)
        XCTAssertEqual(r.sleep.totalSleepMin, 480, accuracy: 0.01)
        XCTAssertEqual(r.sleep.lightMin, 60, accuracy: 0.01)
        XCTAssertEqual(r.sleep.efficiency, 1, accuracy: 0.001)
        XCTAssertFalse(r.sleep.stagesKnown)
        XCTAssertEqual(try XCTUnwrap(HypnogramCoverage.fraction(stagesJSON: json, spanSeconds: 28_800)), 0.125,
                       accuracy: 0.001)
    }

    func testAFullyMeasuredNightKeepsItsStages() throws {
        let a = try XCTUnwrap(SleepStageTotals.dailyAggregate(
            ["[{\"start\":0,\"end\":3600,\"stage\":\"deep\"},{\"start\":3600,\"end\":7200,\"stage\":\"wake\"}]"]))
        XCTAssertTrue(a.stagesKnown)
        XCTAssertEqual(a.unmeasuredMin, 0)
        XCTAssertEqual(a.totalSleepMin, 60, accuracy: 0.01)
    }

    /// HRV and resting HR come from the corrected window, not from the scrap that had been detected.
    func testACorrectedNightIsMeasuredOverItsOwnTimes() throws {
        let h = hr(from: -14, to: -1, bpm: 76) + hr(from: -1, to: 6.5) + hr(from: 6.5, to: 9, bpm: 78)
        let rr = h.enumerated().map { i, s in RRInterval(ts: s.ts, rrMs: 60000 / s.bpm + (i % 2 == 0 ? 20 : -20)) }
        let stages = SleepStagerV2.stageSession(start: at(-1), end: at(6.5), grav: [], hr: h, rr: rr, resp: [])
        let row = CachedSleepSession(startTs: at(0), endTs: at(6.5), efficiency: 0.2, restingHr: 90, avgHrv: 5,
                                     stagesJSON: AnalyticsEngine.encodeStages(stages), userEdited: true,
                                     startTsAdjusted: at(-1))
        let corrected = try XCTUnwrap(AnalyticsEngine.sleepSession(fromCorrected: row))
        XCTAssertEqual(corrected.start, at(-1))
        XCTAssertNil(corrected.restingHR)
        let r = AnalyticsEngine.analyzeDay(day: day, hr: h, rr: rr, profile: profile, providedSleep: [corrected])
        XCTAssertEqual(r.sleepSessions.count, 1)
        XCTAssertGreaterThan(r.daily.totalSleepMin ?? 0, 300)
        XCTAssertEqual(Double(try XCTUnwrap(r.daily.restingHr)), 53, accuracy: 6)
        XCTAssertGreaterThan(try XCTUnwrap(r.daily.avgHrv), 10)
    }

    /// A pulse that stays high for hours and only sinks towards the morning.
    func testANightThatSinksLateIsFound() throws {
        let h = hr(from: -14, to: -1, bpm: 78)
            + stride(from: at(-1), to: at(4.5), by: 5).map { HRSample(ts: $0, bpm: 63) }
            + stride(from: at(4.5), to: at(7), by: 5).map { HRSample(ts: $0, bpm: 48) }
            + hr(from: 7, to: 9, bpm: 79)
        XCTAssertNil(SleepStager.hrNightRun(dayStart: midnight, hr: h, tzOffsetSeconds: 0),
                     "the narrow band holds the last hours only")
        let found = try XCTUnwrap(SleepStager.hrNightSession(dayStart: midnight, hr: h, rr: [], resp: [], gravity: [],
                                                             tzOffsetSeconds: 0))
        XCTAssertGreaterThan(Double(found.end - found.start) / 3600, 5)
        XCTAssertEqual(Double(found.end - midnight) / 3600, 7, accuracy: 0.35)
    }
}

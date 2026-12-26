import Foundation
import XCTest
import WhoopProtocol
import WhoopStore
@testable import StrandAnalytics

/// The night found in the heart rate when motion is missing for it (`SleepStager.hrNightSession`).
final class SleepStagerHRNightTests: XCTestCase {

    private let day = "2026-07-27"
    private let profile = UserProfile(weightKg: 75, heightCm: 178, age: 30, sex: "male")
    private var midnight: Int { AnalyticsEngine.dayStartUtcSeconds(day) }

    /// One stretch of the synthetic day: hours relative to the day's midnight, and a level in bpm.
    private struct Part { let from: Double; let to: Double; let bpm: Double; let swing: Double }

    private func hr(_ parts: [Part]) -> [HRSample] {
        parts.flatMap { p -> [HRSample] in
            stride(from: midnight + Int(p.from * 3600), to: midnight + Int(p.to * 3600), by: 5).map { ts in
                HRSample(ts: ts, bpm: Int((p.bpm + sin(Double(ts) / 700.0) * p.swing).rounded()))
            }
        }
    }

    private func rr(_ hr: [HRSample]) -> [RRInterval] {
        hr.enumerated().map { i, s in RRInterval(ts: s.ts, rrMs: 60000 / s.bpm + (i % 2 == 0 ? 20 : -20)) }
    }

    /// A wrist that keeps moving, one reading every 5 s, over the given hours.
    private func movingGravity(from: Double, to: Double) -> [GravitySample] {
        stride(from: midnight + Int(from * 3600), to: midnight + Int(to * 3600), by: 5).enumerated().map { i, ts in
            i % 2 == 0 ? GravitySample(ts: ts, x: 1, y: 0, z: 0) : GravitySample(ts: ts, x: 0, y: 1, z: 0)
        }
    }

    private func night(_ hr: [HRSample]) -> SleepSession? {
        SleepStager.hrNightSession(dayStart: midnight, hr: hr, rr: rr(hr), resp: [], gravity: [],
                                   tzOffsetSeconds: 0)
    }

    private let plain = [Part(from: -14, to: -1, bpm: 76, swing: 8), Part(from: -1, to: 6.5, bpm: 53, swing: 3),
                         Part(from: 6.5, to: 9, bpm: 78, swing: 6)]

    /// The reported case: motion for the day before, none for the night, and a clear night in the pulse.
    func testMotionOnlyByDayNoLongerLosesTheNight() throws {
        let h = hr(plain)
        let gravity = movingGravity(from: -14, to: -2)
        let before = AnalyticsEngine.analyzeDay(day: day, hr: h, rr: rr(h), gravity: gravity, profile: profile)
        XCTAssertTrue(before.sleepSessions.isEmpty, "the motion path alone finds nothing here")

        let after = AnalyticsEngine.analyzeDay(day: day, hr: h, rr: rr(h), gravity: gravity, profile: profile,
                                               findNightInHeartRate: true)
        let found = try XCTUnwrap(after.sleepSessions.first)
        XCTAssertEqual(after.sleepSessions.count, 1)
        XCTAssertTrue(found.hrOnly)
        XCTAssertEqual(Double(found.start - midnight) / 3600, -1, accuracy: 0.35)
        XCTAssertEqual(Double(found.end - midnight) / 3600, 6.5, accuracy: 0.35)
        XCTAssertNotNil(after.daily.restingHr)
        XCTAssertNotNil(after.daily.avgHrv)
        XCTAssertGreaterThan(after.daily.totalSleepMin ?? 0, 300)
    }

    /// The night before was much lower: this night is judged against its own low, not against that one.
    func testAHigherNightAfterALowerOneIsFound() throws {
        let h = hr([Part(from: -30, to: -17, bpm: 48, swing: 2), Part(from: -17, to: -0.5, bpm: 77, swing: 7),
                    Part(from: -0.5, to: 7, bpm: 58, swing: 3), Part(from: 7, to: 9, bpm: 79, swing: 5)])
        let found = try XCTUnwrap(night(h))
        XCTAssertEqual(Double(found.start - midnight) / 3600, -0.5, accuracy: 0.35)
        XCTAssertEqual(Double(found.end - midnight) / 3600, 7, accuracy: 0.35)
    }

    func testAnEveningOnTheSofaIsNotTheNight() throws {
        let h = hr([Part(from: -14, to: -4, bpm: 76, swing: 8), Part(from: -4, to: -1, bpm: 67, swing: 3),
                    Part(from: -1, to: 6.5, bpm: 53, swing: 3), Part(from: 6.5, to: 9, bpm: 78, swing: 6)])
        let found = try XCTUnwrap(night(h))
        XCTAssertEqual(Double(found.start - midnight) / 3600, -1, accuracy: 0.35)
    }

    func testAShortTimeUpStaysInsideTheNight() throws {
        let h = hr([Part(from: -14, to: -1, bpm: 76, swing: 8), Part(from: -1, to: 2, bpm: 53, swing: 3),
                    Part(from: 2, to: 2.4, bpm: 80, swing: 3), Part(from: 2.4, to: 6.5, bpm: 54, swing: 3),
                    Part(from: 6.5, to: 9, bpm: 78, swing: 6)])
        let found = try XCTUnwrap(night(h))
        XCTAssertEqual(Double(found.end - found.start) / 3600, 7.5, accuracy: 0.6)
    }

    func testNothingIsClaimedWithoutAClearDrop() {
        XCTAssertNil(night(hr([Part(from: -14, to: 9, bpm: 72, swing: 3)])), "a flat day has no night to see")
        XCTAssertNil(night(hr([Part(from: -14, to: -1, bpm: 76, swing: 8), Part(from: 6.5, to: 9, bpm: 78, swing: 6)])),
                     "no heart rate over the night: the strap was off or silent")
    }

    /// Before 04:00 the night may still be running.
    func testAnUnfinishedNightIsNotJudgedYet() {
        XCTAssertNil(night(hr([Part(from: -14, to: -2, bpm: 76, swing: 8), Part(from: -2, to: 2.5, bpm: 53, swing: 3)])))
    }

    /// A day whose night the motion path did find must come out exactly as before.
    func testANightFoundByMotionIsLeftAlone() {
        let h = hr(plain)
        let still = stride(from: midnight - 3600, to: midnight + Int(6.5 * 3600), by: 5)
            .map { GravitySample(ts: $0, x: 0, y: 0, z: 1) }
        let gravity = movingGravity(from: -14, to: -1) + still + movingGravity(from: 6.5, to: 9)
        let off = AnalyticsEngine.analyzeDay(day: day, hr: h, rr: rr(h), gravity: gravity, profile: profile)
        let on = AnalyticsEngine.analyzeDay(day: day, hr: h, rr: rr(h), gravity: gravity, profile: profile,
                                            findNightInHeartRate: true)
        XCTAssertFalse(off.sleepSessions.isEmpty)
        XCTAssertEqual(off.sleepSessions, on.sleepSessions)
        XCTAssertEqual(on.daily.sleepHrOnly, false)
    }
}

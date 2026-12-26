import XCTest
import WhoopProtocol
@testable import StrandAnalytics

final class RoomHistoryTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Int {
        Int(calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!.timeIntervalSince1970)
    }

    private func sample(_ ts: Int, co2: Int? = 800, temp: Int? = 210, humidity: Int? = 45, lux: Int? = 100) -> DisplayRoomSample {
        DisplayRoomSample(ts: ts, co2Ppm: co2, temperatureDeciC: temp, humidityPct: humidity, lux: lux)
    }

    private func phase(_ start: Int, _ end: Int, _ kind: DisplayPhase.Kind = .study) -> DisplayPhase {
        DisplayPhase(endTs: end, startTs: start, kind: kind, flags: 0, plannedMin: 50)
    }

    // MARK: - Lines

    func testAGapOverFifteenMinutesBreaksTheLine() {
        let t = 1_766_700_000
        let points = RoomHistory.points([t, t + 300, t + 1_200, t + 2_400].map { sample($0) }, bucket: 300)
        let runs = RoomHistory.stretches(points, bucket: 300) { $0.co2 }
        XCTAssertEqual(runs.map { run in run.map { $0.ts } }, [[t, t + 300, t + 1_200], [t + 2_400]])
    }

    func testAMissingValueBreaksOnlyItsOwnLine() {
        let t = 1_766_700_000
        let samples = (0..<8).map { sample(t + $0 * 300, co2: (2...5).contains($0) ? nil : 700) }
        let points = RoomHistory.points(samples, bucket: 300)
        XCTAssertEqual(RoomHistory.stretches(points, bucket: 300) { $0.co2 }.count, 2)
        XCTAssertEqual(RoomHistory.stretches(points, bucket: 300) { $0.humidity }.count, 1)
    }

    func testCondensingKeepsTheHighestCO2() {
        let t = 1_766_700_000 / 1_800 * 1_800
        let samples = [600, 700, 1_900, 600, 600, 700].enumerated().map { sample(t + $0.offset * 300, co2: $0.element) }
        let points = RoomHistory.points(samples, bucket: 1_800)
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points[0].co2, 850)
        XCTAssertEqual(points[0].co2Max, 1_900)
        XCTAssertEqual(points[0].ts, t + 900)
        XCTAssertEqual(points[0].temperatureC ?? 0, 21, accuracy: 0.001)
    }

    func testAnEmptyBucketBreaksACondensedLine() {
        let t = 1_766_700_000 / 1_800 * 1_800
        let samples = [t, t + 1_800, t + 5_400].map { sample($0) }
        let points = RoomHistory.points(samples, bucket: 1_800)
        XCTAssertEqual(RoomHistory.stretches(points, bucket: 1_800) { $0.co2 }.map(\.count), [2, 1])
    }

    func testARangeNeverDrawsTooManyPoints() {
        XCTAssertEqual(RoomHistory.bucketSeconds(span: 10 * 3_600), 300)
        // A day with 25 hours still keeps every reading.
        XCTAssertEqual(RoomHistory.bucketSeconds(span: 25 * 3_600), 300)
        for days in [7, 30, 90, 365, 1_200] {
            let span = days * 86_400
            XCTAssertLessThanOrEqual(span / RoomHistory.bucketSeconds(span: span), 360, "\(days) days")
        }
    }

    // MARK: - Study phases

    func testAShortPauseJoinsTwoStudyPhases() {
        let t = 1_766_700_000
        let phases = [phase(t, t + 1_500), phase(t + 1_620, t + 3_000), phase(t + 3_121, t + 4_000),
                      phase(t + 4_000, t + 4_300, .pause)]
        XCTAssertEqual(RoomHistory.spans(phases, kind: .study),
                       [RoomHistory.Span(start: t, end: t + 3_000), RoomHistory.Span(start: t + 3_121, end: t + 4_000)])
        XCTAssertEqual(RoomHistory.spans(phases, kind: .pause), [RoomHistory.Span(start: t + 4_000, end: t + 4_300)])
    }

    func testAPhaseOverMidnightIsSplitBetweenTheDays() {
        let midnight = at(2026, 1, 15, 0)
        let phases = [phase(midnight - 1_800, midnight + 600)]
        let before = RoomHistory.study(phases, samples: [], from: at(2026, 1, 14, 0), to: midnight)
        let after = RoomHistory.study(phases, samples: [], from: midnight, to: at(2026, 1, 16, 0))
        XCTAssertEqual(before, RoomHistory.Study(seconds: 1_800, meanCO2: nil))
        XCTAssertEqual(after?.seconds, 600)
        XCTAssertNil(RoomHistory.study(phases, samples: [], from: at(2026, 1, 16, 0), to: at(2026, 1, 17, 0)))
    }

    func testCO2WhileStudyingWeighsByTheSharedTime() {
        let t = 1_766_700_000
        // 100 s of the first reading, all of the second, none of the third.
        let result = RoomHistory.study([phase(t + 200, t + 600)],
                                       samples: [sample(t, co2: 1_000), sample(t + 300, co2: 600), sample(t + 600, co2: 5_000)],
                                       from: t, to: t + 3_600)
        XCTAssertEqual(result?.seconds, 400)
        XCTAssertEqual(result?.meanCO2 ?? 0, 700, accuracy: 0.001)
    }

    func testStudyDaysAreNewestFirstAndSkipEmptyDays() {
        let phases = [phase(at(2026, 3, 27, 10), at(2026, 3, 27, 11)),
                      phase(at(2026, 3, 28, 23, 30), at(2026, 3, 29, 0, 30)),
                      phase(at(2026, 3, 29, 22), at(2026, 3, 29, 23))]
        let samples = stride(from: at(2026, 3, 29, 22), to: at(2026, 3, 29, 23), by: 300).map { sample($0, co2: 900) }
        let days = RoomHistory.studyDays(phases, samples: samples, from: at(2026, 3, 25, 0), to: at(2026, 3, 30, 12),
                                         calendar: calendar)
        XCTAssertEqual(days.map(\.day), [at(2026, 3, 29, 0), at(2026, 3, 28, 0), at(2026, 3, 27, 0)])
        // The 29th has 23 hours; the hour before its midnight still counts for it.
        XCTAssertEqual(days.map(\.study.seconds), [5_400, 1_800, 3_600])
        XCTAssertEqual(days[0].study.meanCO2, 900)
        XCTAssertNil(days[1].study.meanCO2)
        XCTAssertEqual(RoomHistory.studyDays(phases, samples: [], from: at(2026, 3, 25, 0), to: at(2026, 3, 30, 12),
                                             calendar: calendar, limit: 1).count, 1)
    }

    // MARK: - The night

    func testTheNightIsTheRecordedSleep() {
        let sleep = RoomHistory.Span(start: at(2026, 1, 14, 23, 10), end: at(2026, 1, 15, 6, 50))
        let nap = RoomHistory.Span(start: at(2026, 1, 15, 7, 30), end: at(2026, 1, 15, 8, 0))
        let old = RoomHistory.Span(start: at(2026, 1, 13, 23), end: at(2026, 1, 14, 7))
        let now = Date(timeIntervalSince1970: TimeInterval(at(2026, 1, 15, 9)))
        XCTAssertEqual(RoomHistory.night(now: now, sleeps: [old, sleep, nap], calendar: calendar), sleep)
    }

    func testWithoutSleepTheNightIsTenToEight() {
        let now = Date(timeIntervalSince1970: TimeInterval(at(2026, 1, 15, 9)))
        XCTAssertEqual(RoomHistory.night(now: now, sleeps: [], calendar: calendar),
                       RoomHistory.Span(start: at(2026, 1, 14, 22), end: at(2026, 1, 15, 8)))
        let early = Date(timeIntervalSince1970: TimeInterval(at(2026, 1, 15, 5)))
        XCTAssertEqual(RoomHistory.night(now: early, sleeps: [], calendar: calendar).end, at(2026, 1, 15, 5))
    }

    func testSleepSpansJoinDoublesAndKeepNaps() {
        let t = 1_766_700_000
        func span(_ from: Int, _ to: Int) -> RoomHistory.Span { RoomHistory.Span(start: t + from, end: t + to) }
        let sleeps = [span(40_000, 43_000), span(0, 20_000), span(100, 21_000), span(21_060, 28_000),
                      span(-9_000, -5_000), span(90_000, 95_000), span(30_000, 30_000)]
        XCTAssertEqual(RoomHistory.sleepSpans(sleeps, from: t, to: t + 86_400), [span(0, 28_000), span(40_000, 43_000)])
        // A night that began before the window still shows.
        XCTAssertEqual(RoomHistory.sleepSpans(sleeps, from: t + 10_000, to: t + 30_000), [span(0, 28_000)])
        XCTAssertEqual(RoomHistory.sleepSpans([], from: t, to: t + 86_400), [])
    }

    func testTheNightWindowShowsWhereSleepStartsAndEnds() {
        let night = RoomHistory.Span(start: 100_000, end: 125_000)
        let margin = RoomHistory.nightMarginSeconds
        XCTAssertEqual(RoomHistory.nightWindow(night, sleeps: [night], now: 200_000),
                       RoomHistory.Span(start: 100_000 - margin, end: 125_000 + margin))
        XCTAssertEqual(RoomHistory.nightWindow(night, sleeps: [night], now: 125_600).end, 125_600)
        XCTAssertEqual(RoomHistory.nightWindow(night, sleeps: [], now: 200_000), night)
    }

    /// The clocks go forward and back at night; 22:00 to 08:00 is then nine or eleven hours long.
    func testTheNightOfAClockChange() {
        let spring = RoomHistory.night(now: Date(timeIntervalSince1970: TimeInterval(at(2026, 3, 29, 9))), sleeps: [], calendar: calendar)
        XCTAssertEqual(spring.seconds, 9 * 3_600)
        let autumn = RoomHistory.night(now: Date(timeIntervalSince1970: TimeInterval(at(2026, 10, 25, 9))), sleeps: [], calendar: calendar)
        XCTAssertEqual(autumn.seconds, 11 * 3_600)
    }

    func testTheNightSummary() {
        let t = 1_766_700_000
        let samples = (0..<12).map { sample(t + $0 * 300, co2: $0 == 7 ? 1_910 : 1_000) }
        let summary = RoomHistory.co2Summary(samples)
        XCTAssertEqual(summary?.max, 1_910)
        XCTAssertEqual(summary?.maxTs, t + 2_100)
        XCTAssertEqual(summary?.mean ?? 0, 1_075.83, accuracy: 0.01)
        XCTAssertNil(RoomHistory.co2Summary(Array(samples.prefix(11))))
    }

    // MARK: - Scales

    func testScalesAreFixedAndClamped() {
        XCTAssertEqual(RoomHistory.Scale.co2.position(400), 0)
        XCTAssertEqual(RoomHistory.Scale.co2.position(1_200), 0.5)
        XCTAssertEqual(RoomHistory.Scale.co2.position(5_000), 1)
        XCTAssertEqual(RoomHistory.Scale.temperature.position(22.5), 0.5)
        XCTAssertEqual(RoomHistory.Scale.humidity.position(50), 0.5)
        XCTAssertEqual(RoomHistory.Scale.light.position(0), 0)
        XCTAssertEqual(RoomHistory.Scale.light.position(10), 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(RoomHistory.Scale.light.position(1_000), 1, accuracy: 0.0001)
    }
}

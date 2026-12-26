import Foundation
import WhoopProtocol

// RoomHistory.swift — what the room chart and its sentences are made of, from the desk display's readings.
//
// Averages, maxima and spans of what was measured. Nothing is filled in and nothing is interpreted: a gap
// stays a gap, and a span without enough readings gives no sentence.

public enum RoomHistory {

    /// A hole longer than this breaks the line.
    public static let maxGapSeconds = 900
    /// Study phases closer together than this are drawn as one: a short pause of the timer ends a phase.
    public static let joinSeconds = 120

    // MARK: - Points to draw

    /// One drawn moment. `co2Max` is the highest reading of the span a condensed point stands for.
    public struct Point: Equatable, Sendable {
        public let ts: Int
        public let co2: Double?
        public let co2Max: Double?
        public let temperatureC: Double?
        public let humidity: Double?
        public let lux: Double?

        public init(ts: Int, co2: Double?, co2Max: Double?, temperatureC: Double?, humidity: Double?, lux: Double?) {
            self.ts = ts
            self.co2 = co2
            self.co2Max = co2Max
            self.temperatureC = temperatureC
            self.humidity = humidity
            self.lux = lux
        }
    }

    /// How many seconds one point stands for, so a range never draws more than about 360 of them. One night
    /// and one day keep every reading.
    public static func bucketSeconds(span: Int) -> Int {
        let step = DisplayHistory.roomStepSeconds
        guard span > 90_000 else { return step }
        let sizes = [1_800, 3_600, 7_200, 21_600, 43_200, 86_400]
        let wanted = span / 360
        if let size = sizes.first(where: { $0 >= wanted }) { return size }
        return (wanted + 86_399) / 86_400 * 86_400
    }

    /// `samples` (oldest first) condensed to one point per `bucket` seconds, counted from `origin`. A value
    /// missing throughout a bucket stays missing. A condensed point sits in the middle of its span.
    public static func points(_ samples: [DisplayRoomSample], bucket: Int, origin: Int = 0) -> [Point] {
        guard bucket > DisplayHistory.roomStepSeconds else {
            return samples.map {
                Point(ts: $0.ts, co2: $0.co2Ppm.map(Double.init), co2Max: $0.co2Ppm.map(Double.init),
                      temperatureC: $0.temperatureC, humidity: $0.humidityPct.map(Double.init),
                      lux: $0.lux.map(Double.init))
            }
        }
        var out: [Point] = []
        var open: [DisplayRoomSample] = []
        var index = Int.min
        func close() {
            guard !open.isEmpty else { return }
            let co2 = open.compactMap(\.co2Ppm)
            out.append(Point(ts: origin + index * bucket + bucket / 2,
                             co2: mean(co2.map(Double.init)), co2Max: co2.max().map(Double.init),
                             temperatureC: mean(open.compactMap(\.temperatureC)),
                             humidity: mean(open.compactMap { $0.humidityPct.map(Double.init) }),
                             lux: mean(open.compactMap { $0.lux.map(Double.init) })))
            open.removeAll(keepingCapacity: true)
        }
        for sample in samples {
            let i = Int((Double(sample.ts - origin) / Double(bucket)).rounded(.down))
            if i != index { close(); index = i }
            open.append(sample)
        }
        close()
        return out
    }

    /// One value's line as unbroken stretches of (time, value). A missing value or a hole ends a stretch.
    public static func stretches(_ points: [Point], bucket: Int,
                                 value: (Point) -> Double?) -> [[(ts: Int, value: Double)]] {
        // A condensed line skips a whole empty bucket only when that bucket is empty.
        let limit = bucket > DisplayHistory.roomStepSeconds ? max(maxGapSeconds, bucket) : maxGapSeconds
        var out: [[(ts: Int, value: Double)]] = []
        var run: [(ts: Int, value: Double)] = []
        for point in points {
            guard let v = value(point) else { continue }
            if let last = run.last, point.ts - last.ts > limit {
                out.append(run)
                run = []
            }
            run.append((point.ts, v))
        }
        if !run.isEmpty { out.append(run) }
        return out
    }

    // MARK: - Study phases

    public struct Span: Equatable, Sendable {
        public let start: Int
        public let end: Int

        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }

        public var seconds: Int { end - start }
    }

    /// The phases of one kind as spans, those no more than `joinSeconds` apart joined into one.
    public static func spans(_ phases: [DisplayPhase], kind: DisplayPhase.Kind) -> [Span] {
        var out: [Span] = []
        for phase in phases.filter({ $0.kind == kind }).sorted(by: { $0.startTs < $1.startTs }) {
            if let last = out.last, phase.startTs - last.end <= joinSeconds {
                out[out.count - 1] = Span(start: last.start, end: max(last.end, phase.endTs))
            } else {
                out.append(Span(start: phase.startTs, end: phase.endTs))
            }
        }
        return out
    }

    /// The recorded sleeps that touch `[from, to]`, oldest first. The same night stored twice, or in blocks no
    /// more than `joinSeconds` apart, is one span.
    public static func sleepSpans(_ sleeps: [Span], from: Int, to: Int) -> [Span] {
        var out: [Span] = []
        for sleep in sleeps.filter({ $0.seconds > 0 && $0.end > from && $0.start < to })
            .sorted(by: { $0.start < $1.start }) {
            if let last = out.last, sleep.start - last.end <= joinSeconds {
                out[out.count - 1] = Span(start: last.start, end: max(last.end, sleep.end))
            } else {
                out.append(sleep)
            }
        }
        return out
    }

    /// Study time and the mean CO₂ during it inside `[from, to)`. The time counts the phases themselves, not
    /// the joined spans, so a pause is not studied time. nil when nothing was studied.
    public struct Study: Equatable, Sendable {
        public let seconds: Int
        public let meanCO2: Double?
    }

    public static func study(_ phases: [DisplayPhase], samples: [DisplayRoomSample], from: Int, to: Int) -> Study? {
        let parts = phases.filter { $0.kind == .study }.compactMap { p -> Span? in
            let start = max(p.startTs, from), end = min(p.endTs, to)
            return end > start ? Span(start: start, end: end) : nil
        }
        guard !parts.isEmpty else { return nil }
        // Each reading stands for its five minutes and counts for as much of them as was studied.
        var sum = 0.0, weight = 0.0
        for sample in samples {
            guard let co2 = sample.co2Ppm else { continue }
            let end = sample.ts + DisplayHistory.roomStepSeconds
            let shared = parts.reduce(0) { $0 + max(0, min($1.end, end) - max($1.start, sample.ts)) }
            sum += Double(co2) * Double(shared)
            weight += Double(shared)
        }
        return Study(seconds: parts.reduce(0) { $0 + $1.seconds }, meanCO2: weight > 0 ? sum / weight : nil)
    }

    /// One calendar day with study time.
    public struct StudyDay: Equatable, Sendable {
        /// Start of the local day.
        public let day: Int
        public let study: Study
    }

    /// The days of `[from, to]` with study time, newest first, at most `limit`. `samples` oldest first.
    public static func studyDays(_ phases: [DisplayPhase], samples: [DisplayRoomSample], from: Int, to: Int,
                                 calendar: Calendar, limit: Int = 30) -> [StudyDay] {
        var out: [StudyDay] = []
        var day = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(to)))
        while out.count < limit, Int(day.timeIntervalSince1970) + 26 * 3_600 > from {
            // The next midnight by the calendar: a day with a clock change is not 24 hours long.
            guard let next = calendar.date(byAdding: .day, value: 1, to: day),
                  let previous = calendar.date(byAdding: .day, value: -1, to: day), previous < day else { break }
            let start = max(from, Int(day.timeIntervalSince1970)), end = min(to, Int(next.timeIntervalSince1970))
            let studied = phases.filter { $0.kind == .study && $0.endTs > start && $0.startTs < end }
            if !studied.isEmpty {
                let first = lowerBound(samples, start - DisplayHistory.roomStepSeconds)
                let window = samples[first..<max(first, lowerBound(samples, end))]
                if let result = study(studied, samples: Array(window), from: start, to: end) {
                    out.append(StudyDay(day: Int(day.timeIntervalSince1970), study: result))
                }
            }
            day = previous
        }
        return out
    }

    /// Index of the first sample at or after `ts`.
    private static func lowerBound(_ samples: [DisplayRoomSample], _ ts: Int) -> Int {
        var lo = 0, hi = samples.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].ts < ts { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: - The night

    /// The night a morning looks back on: the recorded sleep that ended last, when it ended within the 18
    /// hours before `now`; else 22:00 to 08:00 (or to `now`, when it is earlier).
    public static func night(now: Date, sleeps: [Span], calendar: Calendar) -> Span {
        let nowTs = Int(now.timeIntervalSince1970)
        let recent = sleeps.filter { $0.end <= nowTs && $0.end > nowTs - 18 * 3_600 && $0.seconds >= 3 * 3_600 }
        if let last = recent.max(by: { $0.end < $1.end }) { return last }
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today.addingTimeInterval(-86_400)
        // By the wall clock, so the night of a clock change starts and ends at the right hour too.
        let start = calendar.date(bySettingHour: 22, minute: 0, second: 0, of: yesterday) ?? yesterday
        let end = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: today) ?? today
        return Span(start: Int(start.timeIntervalSince1970), end: max(Int(start.timeIntervalSince1970) + 3_600,
                                                                      min(Int(end.timeIntervalSince1970), nowTs)))
    }

    /// Room drawn before and after a recorded night, so its start and end can be seen.
    public static let nightMarginSeconds = 45 * 60

    /// What the night's chart shows: a recorded sleep with a margin on both sides, never past `now`; without a
    /// recorded sleep the night's hours as they are.
    public static func nightWindow(_ night: Span, sleeps: [Span], now: Int) -> Span {
        guard sleeps.contains(night) else { return night }
        return Span(start: night.start - nightMarginSeconds, end: max(night.end, min(night.end + nightMarginSeconds, now)))
    }

    public struct CO2Summary: Equatable, Sendable {
        public let mean: Double
        public let max: Int
        public let maxTs: Int
    }

    /// Mean and highest CO₂ over the samples, or nil with under an hour of readings.
    public static func co2Summary(_ samples: [DisplayRoomSample]) -> CO2Summary? {
        let values = samples.compactMap { s in s.co2Ppm.map { (ts: s.ts, ppm: $0) } }
        guard values.count >= 3_600 / DisplayHistory.roomStepSeconds,
              let top = values.max(by: { $0.ppm < $1.ppm }) else { return nil }
        return CO2Summary(mean: Double(values.reduce(0) { $0 + $1.ppm }) / Double(values.count),
                          max: top.ppm, maxTs: top.ts)
    }

    // MARK: - Scales

    /// Each line's own FIXED scale, as 0…1. Never stretched to a day's range, so a quiet day looks quiet and
    /// two days can be compared. Outside the scale a value sits on its edge.
    public enum Scale: CaseIterable, Sendable {
        case co2, temperature, humidity, light

        public func position(_ value: Double) -> Double {
            let raw: Double
            switch self {
            case .co2: raw = (value - 400) / 1_600
            case .temperature: raw = (value - 15) / 15
            case .humidity: raw = (value - 20) / 60
            // Logarithmic from 1 to 1,000 lux; darkness sits on the lower edge.
            case .light: raw = log10(Swift.max(value, 1)) / 3
            }
            return Swift.min(1, Swift.max(0, raw))
        }
    }

    private static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}

import Foundation

// TreadmillTest.swift — VO₂max from a guided walk on a treadmill.
//
// The speed stays at a brisk walk and the INCLINE does the work, so nobody has to run. Each stage lasts long enough for
// the heart rate to settle; its last minute is the reading. The oxygen a walk costs is known from speed and incline
// (ACSM walking equation), and the share of the capacity it used is read off the heart-rate reserve, exactly as
// `VO2MaxEstimator` does for a run. One stage is a rough figure; the result is the MEDIAN of the usable stages, with
// their standard deviation as the honest spread.
//
// FIXED PROTOCOL: warm-up, six work stages, cool-down — always the same 25 minutes, so weekly tests compare stage by
// stage. SUBMAXIMAL: above 85 % of HRmax the walker drops to the cool-down at once. Pure: no clock, no strap, no screen.

public enum TreadmillTest {

    public enum Kind: String, Sendable {
        case warmup, work, cooldown
    }

    public struct Stage: Equatable, Sendable {
        public let seconds: Int
        public let speedKmh: Double
        public let gradePercent: Double
        public let kind: Kind
        /// Warm-up and cool-down are walked but never read.
        public var isWarmup: Bool { kind == .warmup }
        public var isCooldown: Bool { kind == .cooldown }
        public var isWork: Bool { kind == .work }
    }

    /// What one finished stage measured.
    public struct Reading: Equatable, Sendable {
        public let speedKmh: Double
        public let gradePercent: Double
        public let heartRate: Double
        public init(speedKmh: Double, gradePercent: Double, heartRate: Double) {
            self.speedKmh = speedKmh
            self.gradePercent = gradePercent
            self.heartRate = heartRate
        }
    }

    public struct Result: Equatable, Sendable {
        public let vo2max: Double
        /// Standard deviation between the stages.
        public let spread: Double
        public let stages: Int
    }

    // MARK: The plan

    public static let warmupSeconds = 240
    public static let stageSeconds = 180
    public static let cooldownSeconds = 180
    public static let warmupKmh = 4.5
    public static let workKmh = 5.5
    public static let cooldownKmh = 4.0
    public static let workGrades: [Double] = [2, 4, 6, 8, 10, 12]

    /// The full protocol. `lowestGrade` is the treadmill's floor; it lifts warm-up and cool-down only.
    public static func planned(lowestGrade: Double = 0) -> [Stage] {
        let easy = Swift.max(0, lowestGrade)
        var stages: [Stage] = [Stage(seconds: warmupSeconds, speedKmh: warmupKmh, gradePercent: easy, kind: .warmup)]
        for g in workGrades {
            stages.append(Stage(seconds: stageSeconds, speedKmh: workKmh, gradePercent: Swift.max(g, easy), kind: .work))
        }
        stages.append(Stage(seconds: cooldownSeconds, speedKmh: cooldownKmh, gradePercent: easy, kind: .cooldown))
        return stages
    }

    public static let plan: [Stage] = planned()
    public static var workStageCount: Int { workGrades.count }

    public static func totalSeconds(_ stages: [Stage] = plan) -> Int {
        stages.reduce(0) { $0 + $1.seconds }
    }

    /// The seconds at the end of a stage its heart rate is averaged over.
    public static let readingSeconds = 60
    /// Where the walking equation holds.
    public static let speedRange: ClosedRange<Double> = 3...7
    public static let gradeRange: ClosedRange<Double> = 0...15
    /// The share of the heart-rate reserve a stage has to use to be a reading.
    public static let reserveBand: ClosedRange<Double> = 0.40...0.90
    public static let minStages = 2

    /// The safety line: above it the walker goes straight to the cool-down.
    public static func ceiling(hrMax: Double) -> Double { 0.85 * hrMax }

    // MARK: Units

    /// Treadmill "5" in percent is 5 m rise per 100 m, i.e. atan(0.05) ≈ 2.9°.
    public static func degrees(fromGradePercent g: Double) -> Double { atan(g / 100) * 180 / Double.pi }
    public static func gradePercent(fromDegrees d: Double) -> Double { tan(d * Double.pi / 180) * 100 }
    public static let kmPerMile = 1.609344
    public static func mph(fromKmh k: Double) -> Double { k / kmPerMile }
    public static func kmh(fromMph m: Double) -> Double { m * kmPerMile }

    /// Distance walked over legs of constant speed.
    public static func distanceMeters(_ legs: [(speedKmh: Double, seconds: Double)]) -> Double {
        legs.reduce(0.0) { $0 + Swift.max(0, $1.speedKmh) / 3.6 * Swift.max(0, $1.seconds) }
    }

    // MARK: The estimate

    /// ACSM walking: 3.5 + 0.1 × speed + 1.8 × speed × grade, speed in m/min. Nil outside where it holds.
    public static func cost(speedKmh: Double, gradePercent: Double) -> Double? {
        guard speedRange.contains(speedKmh), gradeRange.contains(gradePercent) else { return nil }
        let speed = speedKmh * 1000 / 60
        return 3.5 + 0.1 * speed + 1.8 * speed * gradePercent / 100
    }

    /// VO₂max from one stage, or nil when it was too easy, too hard or outside the equation.
    public static func fromReading(_ r: Reading, restingHr: Double, hrMax: Double) -> Double? {
        guard let cost = cost(speedKmh: r.speedKmh, gradePercent: r.gradePercent), hrMax > restingHr + 20,
              r.heartRate.isFinite else { return nil }
        let reserve = (r.heartRate - restingHr) / (hrMax - restingHr)
        guard reserveBand.contains(reserve) else { return nil }
        let v = 3.5 + (cost - 3.5) / reserve
        return VO2MaxEstimator.plausible.contains(v) ? v : nil
    }

    /// The test's result, or nil with fewer than `minStages` usable stages.
    public static func result(_ readings: [Reading], restingHr: Double, hrMax: Double) -> Result? {
        let values = readings.compactMap { fromReading($0, restingHr: restingHr, hrMax: hrMax) }.sorted()
        guard values.count >= minStages else { return nil }
        let mid = values.count / 2
        let median = values.count % 2 == 1 ? values[mid] : (values[mid - 1] + values[mid]) / 2
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count - 1)
        return Result(vo2max: median, spread: variance.squareRoot(), stages: values.count)
    }

    // MARK: Week to week

    /// One work stage's settled heart rate, kept to compare tests.
    public struct StageHeart: Codable, Equatable, Sendable {
        /// 1-based work stage.
        public let stage: Int
        public let speedKmh: Double
        public let gradePercent: Double
        public let heartRate: Double
        public init(stage: Int, speedKmh: Double, gradePercent: Double, heartRate: Double) {
            self.stage = stage
            self.speedKmh = speedKmh
            self.gradePercent = gradePercent
            self.heartRate = heartRate
        }
    }

    /// One finished test.
    public struct Log: Codable, Equatable, Sendable {
        public let at: Date
        public let vo2max: Double?
        public let spread: Double?
        public let stages: [StageHeart]
        public init(at: Date, vo2max: Double?, spread: Double?, stages: [StageHeart]) {
            self.at = at
            self.vo2max = vo2max
            self.spread = spread
            self.stages = stages
        }
    }

    public struct StageChange: Equatable, Sendable {
        public let stage: Int
        public let now: Double
        public let before: Double?
        /// Negative = lower heart rate at the same work = fitter.
        public var delta: Double? { before.map { now - $0 } }
    }

    /// This test's stages against the previous one at the SAME speed and incline; a changed setting has no partner.
    public static func compare(_ current: [StageHeart], with previous: [StageHeart]) -> [StageChange] {
        current.map { c in
            let partner = previous.first {
                abs($0.speedKmh - c.speedKmh) < 0.05 && abs($0.gradePercent - c.gradePercent) < 0.05
            }
            return StageChange(stage: c.stage, now: c.heartRate, before: partner?.heartRate)
        }
    }

    /// Mean heart-rate change over the stages that have a partner, or nil without any.
    public static func meanChange(_ changes: [StageChange]) -> Double? {
        let deltas = changes.compactMap(\.delta)
        guard !deltas.isEmpty else { return nil }
        return deltas.reduce(0, +) / Double(deltas.count)
    }

    /// The next `weeks` Saturdays at `hour`, minus one whose week already holds a test (the six days before it).
    public static func reminderDates(now: Date, lastTest: Date?, weeks: Int, hour: Int = 9,
                                     calendar: Calendar) -> [Date] {
        var out: [Date] = []
        var cursor = now
        let match = DateComponents(hour: hour, minute: 0, second: 0, weekday: 7)
        for _ in 0..<Swift.max(0, weeks) {
            guard let next = calendar.nextDate(after: cursor, matching: match, matchingPolicy: .nextTime) else { break }
            cursor = next
            if let lastTest, lastTest <= next, next.timeIntervalSince(lastTest) < 6 * 86_400 { continue }
            out.append(next)
        }
        return out
    }
}

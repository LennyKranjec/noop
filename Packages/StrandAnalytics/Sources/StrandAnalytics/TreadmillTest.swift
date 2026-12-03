import Foundation

// TreadmillTest.swift — VO₂max from a guided walk on a treadmill.
//
// The speed stays at a brisk walk and the INCLINE does the work, so nobody has to run. Each stage lasts long enough for
// the heart rate to settle; its last minute is the reading. The oxygen a walk costs is known from speed and incline
// (ACSM walking equation), and the share of the capacity it used is read off the heart-rate reserve, exactly as
// `VO2MaxEstimator` does for a run. One stage is a rough figure; the result is the MEDIAN of the usable stages, with
// their standard deviation as the honest spread.
//
// SUBMAXIMAL. The test ends at 85 % of HRmax at the latest. Pure: no clock, no strap, no screen.

public enum TreadmillTest {

    public struct Stage: Equatable, Sendable {
        public let seconds: Int
        public let speedKmh: Double
        public let gradePercent: Double
        /// A warm-up is walked but never read.
        public let isWarmup: Bool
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

    /// Four minutes of warm-up, then three minutes a stage at the same brisk walk, steeper each time.
    public static let plan: [Stage] = {
        let grades: [Double] = [2, 4, 6, 8, 10, 12]
        let warmup = Stage(seconds: 240, speedKmh: 4.5, gradePercent: 0, isWarmup: true)
        return [warmup] + grades.map { Stage(seconds: 180, speedKmh: 5.5, gradePercent: $0, isWarmup: false) }
    }()

    /// The seconds at the end of a stage its heart rate is averaged over.
    public static let readingSeconds = 60
    /// Where the walking equation holds.
    public static let speedRange: ClosedRange<Double> = 3...7
    public static let gradeRange: ClosedRange<Double> = 0...15
    /// The share of the heart-rate reserve a stage has to use to be a reading.
    public static let reserveBand: ClosedRange<Double> = 0.40...0.90
    public static let minStages = 2

    /// The heart rate that ends the test.
    public static func ceiling(hrMax: Double) -> Double { 0.85 * hrMax }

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
}

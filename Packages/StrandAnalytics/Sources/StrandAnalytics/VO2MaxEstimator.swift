import Foundation

// VO2MaxEstimator.swift — VO₂max from the wearer's own runs and walks.
//
// WHOOP estimates VO₂max from training. The idea behind every such estimate is the same, and it is
// old, public physiology: at a steady submaximal effort, the oxygen a movement COSTS is known from its
// speed (the ACSM metabolic equations), and the fraction of the wearer's capacity it USED is read off
// their heart rate (the heart-rate reserve tracks the VO₂ reserve almost one-to-one — Swain & Leutholtz
// 1997). Divide one by the other and the result is the capacity itself:
//
//   VO₂(effort)  = 3.5 + 0.2 × speed           running, speed in m/min      (ACSM)
//                = 3.5 + 0.1 × speed           walking
//   %HRR         = (avg HR − resting HR) / (HRmax − resting HR)
//   VO₂max       = 3.5 + (VO₂(effort) − 3.5) / %HRR
//
// So this uses exactly what the app already has for a session with a distance: its duration, its
// distance and its average heart rate, plus the wearer's resting HR and HRmax.
//
// WHAT IT IGNORES, stated plainly: gradient (the equations are for level ground — a hilly run reads
// low), wind, heat, and cardiac drift over a long session. That is why a single session is never the
// answer: it takes the MEDIAN of the most recent valid sessions, and an effort outside the band where
// the method holds (too easy, near-maximal, implausible speeds, too short) is not used at all.
//
// THE WEEKLY ZONES ENTER THROUGH A SECOND, INDEPENDENT MODEL. The HUNT fitness study's non-exercise
// equation (Nes et al. 2011) predicts VO₂max from age, sex, waist, resting HR and a physical-activity
// index built from how many days a week the wearer trains, for how long, and how much of it is in the
// hard zones (4–5). On its own it is rougher (SEE ≈ 5–6 ml/kg/min); but its errors come from different
// places than the run-based figure's — a hilly route, a hot day, a mis-measured distance do not touch it
// — so a weighted blend of the two is steadier than either. The more valid runs there are, the more
// the run-based figure counts: n / (n + 2).
//
// WITH NO USABLE SESSION it uses the zone-based model alone, and with neither (no waist measurement,
// no runs) it falls back to Uth et al. 2004 — 15.3 × HRmax / resting HR — the roughest of the three.
//
// RESTING HR MEANS THE WAKING ONE (O7). All three models were fitted on a resting HR measured awake,
// sitting or lying quietly. The nightly sleep figure runs ~5–10 bpm lower and inflates every estimate
// (~15% through Uth), so callers pass `WakingRestingHR` (the daytime floor, else sleep RHR + offset).

public enum VO2MaxEstimator {

    /// One session the estimator can read.
    public struct Session: Equatable, Sendable {
        public let start: Date
        public let durationS: Double
        public let distanceM: Double
        public let avgHr: Double
        /// Incline in per cent, 0 when it is not known.
        public let gradePercent: Double
        public init(start: Date, durationS: Double, distanceM: Double, avgHr: Double, gradePercent: Double = 0) {
            self.start = start
            self.durationS = durationS
            self.distanceM = distanceM
            self.avgHr = avgHr
            self.gradePercent = gradePercent
        }
    }

    public enum Method: String, Sendable {
        /// Runs / walks blended with the zone-based HUNT model.
        case blended
        /// HUNT (Nes 2011) from age, sex, waist, resting HR and the weekly zone activity index.
        case activityModel
        /// Jackson 1990 from age, sex, weight, height and weekly activity, when there is no waist measurement.
        case bodyModel
        /// From runs / walks: speed against heart-rate reserve.
        case submaximal
        /// Uth 2004: HRmax / resting HR.
        case hrRatio
    }

    public struct Estimate: Equatable, Sendable {
        public let vo2max: Double
        public let method: Method
        /// How many sessions the submaximal median was taken over (0 for the HR-ratio fallback).
        public let sessions: Int
        /// Public so the app layer's banking gate can be unit-tested against a constructed estimate.
        public init(vo2max: Double, method: Method, sessions: Int) {
            self.vo2max = vo2max
            self.method = method
            self.sessions = sessions
        }
    }

    /// The effort band where HR reserve tracks VO₂ reserve well enough to extrapolate from.
    public static let hrrBand: ClosedRange<Double> = 0.50...0.90
    /// Sessions at least this long; shorter ones have not reached a steady heart rate.
    public static let minDurationS: Double = 10 * 60
    public static let maxDurationS: Double = 150 * 60
    /// Speed bands, m/min. Between the two is jogging-or-brisk-walking, where neither equation holds.
    public static let walkBand: ClosedRange<Double> = 50...100
    public static let runBand: ClosedRange<Double> = 134...400
    /// How far back sessions are read, and how many of the newest are pooled.
    public static let lookbackDays = 90
    public static let pooled = 5
    public static let minSessions = 2

    /// VO₂max from one session, or nil when the session is outside where the method holds.
    public static func fromSession(_ s: Session, restingHr: Double, hrMax: Double) -> Double? {
        guard s.durationS >= minDurationS, s.durationS <= maxDurationS, s.distanceM > 0,
              hrMax > restingHr + 20 else { return nil }
        let speed = s.distanceM / (s.durationS / 60)
        let cost: Double
        if runBand.contains(speed) {
            cost = 3.5 + 0.2 * speed + 0.9 * speed * s.gradePercent / 100
        } else if walkBand.contains(speed) {
            cost = 3.5 + 0.1 * speed + 1.8 * speed * s.gradePercent / 100
        } else {
            return nil
        }
        let hrr = (s.avgHr - restingHr) / (hrMax - restingHr)
        guard hrrBand.contains(hrr) else { return nil }
        let vo2max = 3.5 + (cost - 3.5) / hrr
        // A human range; anything outside it is a mis-logged distance or a broken HR trace.
        return plausible.contains(vo2max) ? vo2max : nil
    }

    /// The human range every estimate here must land in; outside it the inputs are wrong, not the wearer.
    public static let plausible: ClosedRange<Double> = 15...90

    /// Uth 2004.
    ///
    /// PLAUSIBILITY-CLAMPED like its two siblings (`fromSession`, `activityModel`). The ratio form has no
    /// interior limit at all: 15.3 · HRmax / RHR is monotone in a single measured number, so a low resting
    /// HR walks the answer straight off the scale — a waking RHR of 26 bpm passes the `> 25` guard and
    /// yields 111, and 30 bpm yields 76.5 for someone who has recorded no exercise whatsoever. Both sibling
    /// estimators refuse a result outside `plausible`; this one banked it. Same refusal here, so an
    /// implausible figure abstains (nil) instead of being presented as a measurement.
    public static func hrRatio(restingHr: Double, hrMax: Double) -> Double? {
        guard restingHr > 25, hrMax > restingHr else { return nil }
        let v = 15.3 * hrMax / restingHr
        return plausible.contains(v) ? v : nil
    }

    /// A week of training as the HUNT activity index reads it: training days per week, minutes per
    /// training day, and the share of that time in zones 4–5. Averaged by the caller over four weeks.
    public struct ActivityWeek: Equatable, Sendable {
        public let activeDays: Int
        public let minutesPerActiveDay: Double
        public let highIntensityFraction: Double
        public init(activeDays: Int, minutesPerActiveDay: Double, highIntensityFraction: Double) {
            self.activeDays = activeDays
            self.minutesPerActiveDay = minutesPerActiveDay
            self.highIntensityFraction = highIntensityFraction
        }
    }

    /// The HUNT non-exercise estimate, or nil without the waist measurement it needs.
    public static func activityModel(age: Double, sex: String, waistCm: Double, restingHr: Double,
                                     week: ActivityWeek) -> Double? {
        guard age > 0, waistCm > 0, restingHr > 0 else { return nil }
        let pai = FitnessAgeEngine.physicalActivityIndex(activeDaysPerWeek: week.activeDays,
                                                         avgActiveMinutesPerDay: week.minutesPerActiveDay,
                                                         highIntensityFraction: week.highIntensityFraction)
        let v = FitnessAgeEngine.estimateVO2max(age: age, sex: sex, waistCm: waistCm,
                                                restingHR: restingHr, paIndex: pai)
        return plausible.contains(v) ? v : nil
    }

    /// The non-exercise estimate without a waist (Jackson et al. 1990, the BMI form): age, sex, weight, height and a
    /// 0–7 activity rating. Rougher than the HUNT one; used only where that cannot be.
    public static func bodyModel(age: Double, sex: String, weightKg: Double, heightCm: Double,
                                 hardMinutesPerWeek: Double, activeMinutesPerWeek: Double) -> Double? {
        guard age > 0, weightKg > 20, heightCm > 100 else { return nil }
        let rating: Double
        if hardMinutesPerWeek >= 180 { rating = 7 }
        else if hardMinutesPerWeek >= 60 { rating = 6 }
        else if hardMinutesPerWeek >= 30 { rating = 5 }
        else if hardMinutesPerWeek >= 10 { rating = 4 }
        else if activeMinutesPerWeek >= 60 { rating = 3 }
        else if activeMinutesPerWeek >= 10 { rating = 2 }
        else { rating = 1 }
        let metres = heightCm / 100
        let bmi = weightKg / (metres * metres)
        let male: Double = sex == "female" ? 0 : (sex == "male" ? 1 : 0.5)
        let terms: [Double] = [56.363, 1.921 * rating, -0.381 * age, -0.754 * bmi, 10.987 * male]
        let v = terms.reduce(0, +)
        return plausible.contains(v) ? v : nil
    }

    /// The estimate as of `now`: runs blended with the zone model, whichever of them exists, else the
    /// HR ratio.
    public static func estimate(sessions: [Session], restingHr: Double?, hrMax: Double?,
                                activityModel: Double?, activityMethod: Method = .activityModel,
                                now: Date = Date()) -> Estimate? {
        let runs = estimate(sessions: sessions, restingHr: restingHr, hrMax: hrMax, now: now)
        switch (runs, activityModel) {
        case let (r?, a?) where r.method == .submaximal:
            let w = Double(r.sessions) / Double(r.sessions + 2)
            return Estimate(vo2max: w * r.vo2max + (1 - w) * a, method: .blended, sessions: r.sessions)
        case let (_, a?):
            return Estimate(vo2max: a, method: activityMethod, sessions: 0)
        default:
            return runs
        }
    }

    /// The estimate as of `now`: the median of the newest valid sessions, or the HR-ratio fallback.
    public static func estimate(sessions: [Session], restingHr: Double?, hrMax: Double?,
                                now: Date = Date()) -> Estimate? {
        guard let rhr = restingHr, let hrMax else { return nil }
        let cutoff = now.addingTimeInterval(-Double(lookbackDays) * 86_400)
        let valid = sessions
            .filter { $0.start >= cutoff && $0.start <= now }
            .sorted { $0.start > $1.start }
            .compactMap { fromSession($0, restingHr: rhr, hrMax: hrMax) }
            .prefix(pooled)
        if valid.count >= minSessions {
            let sorted = valid.sorted()
            let mid = sorted.count / 2
            let median = sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
            return Estimate(vo2max: median, method: .submaximal, sessions: sorted.count)
        }
        return hrRatio(restingHr: rhr, hrMax: hrMax).map { Estimate(vo2max: $0, method: .hrRatio, sessions: 0) }
    }
}

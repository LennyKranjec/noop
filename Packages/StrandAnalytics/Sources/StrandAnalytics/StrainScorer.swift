import Foundation
import WhoopProtocol

// StrainScorer.swift — cardiovascular load on a 0–100 logarithmic strain ("Effort") scale.
//
// Ported from server/ingest/app/analysis/strain.py. INDEPENDENT implementation of
// published exercise-physiology methods (WHOOP-*like*, not a reproduction of the
// proprietary algorithm; not medical advice).
//
// Scale note: the metric was historically 0–21 (WHOOP's Strain axis); the
// "Charge / Effort / Rest" redesign rescales the OUTPUT to 0–100 by raising
// `maxStrain` 21.0 → 100.0 only. The denominator D = 7201 is unchanged, so the log
// curve and its saturation point (TRIMP 7200 ≈ max) are preserved — a max Effort day
// stays as rare as a 21.0 day used to be. Internal metric key stays `strain`.
//
// Pipeline:
//   1. Heart-Rate Reserve (Karvonen): HRR = HRmax − RHR.
//   2. Per-sample intensity: %HRmax = HR / HRmax × 100 (Edwards) and
//      %HRR = (HR − RHR) / HRR × 100, clamped 0..100 (Banister).
//   3. TRIMP accumulated over the window:
//        a. Edwards 5-zone summation (default): sample contributes its zone weight
//           (1..5 at 50/60/70/80/90 %HRmax cut-offs, AS PUBLISHED) × duration.
//        b. Banister exponential: sample contributes duration × x × 0.64 × e^(b·x), x = ΔHRR.
//
//   O6 — EDWARDS ZONES ARE %HRmax, NOT %HRR. The port used to apply Edwards' 50/60/70/80/90 cut-offs
//   to the heart-rate RESERVE. Edwards (1993) defines them on %HRmax, and the reserve version sits far
//   higher: age 30 (Tanaka 187) / RHR 50 put zone 1 at 118.5 bpm instead of 93.5, so brisk walking and
//   most lifting scored ≈0 Effort. The weights now follow the published table. Banister is untouched
//   (it is DEFINED on ΔHRR). The one consequence worth knowing: under Edwards the resting HR no longer
//   moves a sample's zone — it only gates validity (HRmax must exceed it). WorkoutDetector's z2+
//   qualification gate keeps its tuned Karvonen bands (`karvonenBand`), so which bouts are DETECTED
//   does not move with this fix; only how they are WEIGHTED does.
//   4. Logarithmic compression onto [0, 100]:
//        strain = 100 × ln(TRIMP + 1) / ln(D)
//      D belongs to the METHOD, not to the scorer: Edwards uses `strainDenominator` (7201, from its
//      sex-independent 7200 ceiling), Banister its own sex-dependent ceiling + 1. See
//      `logMapDenominator(method:sex:)` — reusing one for the other silently rescales the axis (#1545).
//
// Log-map calibration after O6 (age 30, HRmax 187, TRIMP = zone-weighted minutes, D = 7201 unchanged):
//   easy walk day      (~60 min ≈ 53 %HRmax, w1)            TRIMP ≈  60 → Effort ≈ 46
//   60-min moderate    (65 %HRmax, w2, + ~30 w1 of the day)  TRIMP ≈ 150 → Effort ≈ 56
//   hard 90-min        (zones 3–4, + ~30 w1 of the day)      TRIMP ≈ 345 → Effort ≈ 66
//   The hard day sits in its 60–80 target band; the walk and moderate days sit ABOVE their 5–15 / 25–40
//   targets. That is a property of ln(TRIMP+1) itself, not of D: the walk:moderate:hard TRIMP ratio is
//   ~1:2.5:5.8 while those bands want ~1:3:7 on the OUTPUT, which a pure log curve cannot produce (any D
//   that puts the moderate day at 35 puts the hard day at ~41). D is therefore LEFT at 7201 — moving it
//   would trade the one band that fits for none — and the 0–21 display is matched to WHOOP per wearer by
//   the app-side StrainCalibration (`EffortStrainCalibration`) instead of by re-tuning this curve.
//
// References: Karvonen 1957 (%HRR); Edwards 1993 (5-zone TRIMP, %HRmax); Banister 1991
// (exponential TRIMP, b = 1.92 men / 1.67 women); Tanaka 2001 (HRmax = 208 − 0.7×age).

public enum StrainScorer {

    // MARK: - Constants (strain.py)

    /// Minimum HR readings before computing strain on a DENSE stream (≈10 min at 1 Hz).
    public static let minReadings: Int = 600
    /// Sparse-stream acceptance (#482/#480): a low-cadence strap — the WHOOP 5/MG sends live
    /// standard HR only ~every 30 s — would need ~5 h of continuous wear to reach `minReadings`,
    /// so Effort sat un-scored (nil → the gauge showed a stale prior-day value) for most of the day.
    /// Also accept once the HR series SPANS at least `minSpanSeconds` of wall-clock with a small
    /// sample floor. This never fabricates load: TRIMP still integrates honestly over whatever HR is
    /// there, so a genuine low-HR day scores 0 either way — it just lets the live gauge reflect TODAY
    /// instead of yesterday. A dense 1 Hz stream is unaffected (it clears `minReadings` first).
    public static let minSparseReadings: Int = 20
    /// Wall-clock coverage (seconds) that qualifies a sparse stream. 600 s = 10 min, matching the
    /// dense gate's ≈10 min of 600 × 1 Hz samples, so both cadences trust the number at the same age.
    public static let minSpanSeconds: Int = 600
    /// Top of the strain ("Effort") scale. Rescaled 21.0 → 100.0 for the
    /// Charge/Effort/Rest redesign; only the output scale changes, the curve does not.
    public static let maxStrain: Double = 100.0

    /// Logarithmic-map denominator D. Chosen so the Edwards daily ceiling
    /// (top zone weight 5 sustained 24 h = 7200) maps to exactly maxStrain:
    /// D = 7200 + 1 = 7201 makes ln(7201)/ln(7201) = 1.
    public static let strainDenominator: Double = 7201.0
    static var lnStrainDenominator: Double { log(strainDenominator) }

    /// Banister's daily ceiling: 24 h held at ΔHRR = 1.0. Unlike Edwards' 7200 this is SEX-DEPENDENT,
    /// because the exponent `b` differs — which is the whole reason `strainDenominator` cannot be reused
    /// for it. Feeding Banister TRIMP through the Edwards denominator would score every day against a
    /// ceiling ~14% (men) or ~32% (women) higher than Banister can actually reach, so nobody would ever
    /// see 100 and the two methods would not be on the same axis. (#1545)
    static func banisterDailyCeiling(b: Double) -> Double {
        24.0 * 60.0 * 1.0 * banisterScale * exp(b)
    }

    /// The %HRR a waking, sedentary body sits at — the "cost of being alive", not training load.
    ///
    /// Banister pays at EVERY intensity by design, which is the point: it catches the intermittent work
    /// Edwards zeroes. The side effect is that sixteen waking hours of doing nothing accumulate real
    /// TRIMP, so a desk day cannot score zero however still you are — while the same day under Edwards,
    /// whose first zone starts at 50% HRmax, scores exactly zero. A 24 h day held at 5% HRR scores 0 under
    /// Edwards and 45 under Banister on the shipped constants. That is not two recipes on one axis; that
    /// is two axes (#1624).
    ///
    /// THIS IS THE ONE TUNED CONSTANT here, and it is a judgement rather than a measurement: low enough
    /// not to erase genuine light activity, high enough that ordinary sitting nets to nothing. Treat it as
    /// calibratable, not as physiology.
    ///
    /// E3 — LOWERED 0.10 → 0.04. The old 0.10 was sized for a resting HR measured ASLEEP, so it also had to
    /// absorb the ~5–10 bpm gap between a sleeping and a waking body. Since O7 the Effort path is handed the
    /// WAKING resting HR (`WakingRestingHR`), which already sits where a seated body sits — keeping 0.10 on
    /// top of it corrected the same gap twice and floored genuine light activity. 0.04 is what is left: the
    /// fidgeting / posture noise above a waking floor.
    public static let banisterSedentaryHRR: Double = 0.04

    /// TRIMP per minute at `banisterSedentaryHRR` — the rate subtracted from every day.
    static func banisterBaselineRatePerMinute(b: Double) -> Double {
        banisterScale * banisterSedentaryHRR * exp(b * banisterSedentaryHRR)
    }

    /// The sedentary TRIMP accrued over `minutes`, subtracted from a day's Banister TRIMP so the axis
    /// starts where Edwards' does. Subtracted from the DENOMINATOR too, so the top is unmoved and a
    /// theoretical maximum day still maps to exactly `maxStrain` — anchoring only the bottom would trade
    /// one mismatched end for the other.
    static func banisterBaseline(minutes: Double, b: Double) -> Double {
        banisterBaselineRatePerMinute(b: b) * minutes
    }


    /// The log-map denominator for a method, so a caller never has to know which constant belongs to
    /// which recipe. Ceiling + 1 in both cases, mirroring how `strainDenominator` was derived, so a
    /// theoretical maximum day maps to exactly `maxStrain` under either method.
    public static func logMapDenominator(method: Method, sex: String) -> Double {
        switch method {
        case .edwards:
            return strainDenominator
        case .banister:
            let b = sex.lowercased().hasPrefix("f") ? banisterBWomen : banisterBMen
            // Ceiling MINUS a full day of sedentary baseline, matching what is subtracted from the day
            // itself, so both ends of the axis line up with Edwards (#1624).
            return banisterDailyCeiling(b: b) - banisterBaseline(minutes: 24.0 * 60.0, b: b) + 1.0
        }
    }

    /// Fallback per-sample duration (minutes) — 1 s at 1 Hz.
    static let fallbackSampleMin: Double = 1.0 / 60.0

    public static let defaultAge: Int = 30
    public static let defaultRestingHR: Double = 60

    /// Minimum HR samples before the observed high-percentile HRmax is trusted.
    public static let hrmaxMinSamples: Int = 600
    /// Upper percentile for the observed-HRmax estimate.
    public static let hrmaxPercentile: Double = 99.5

    /// Banister coefficients.
    public static let banisterScale: Double = 0.64
    public static let banisterBMen: Double = 1.92
    public static let banisterBWomen: Double = 1.67

    /// Edwards zone cut-offs as (%HRmax threshold, weight), highest-first (O6 — as published).
    static let edwardsZones: [(threshold: Double, weight: Int)] = [
        (90.0, 5), (80.0, 4), (70.0, 3), (60.0, 2), (50.0, 1),
    ]

    /// TRIMP accumulation method.
    public enum Method: Sendable, Hashable { case edwards, banister }

    // MARK: - HRmax helpers

    /// Tanaka (2001): HRmax = 208 − 0.7 × age (gender-independent).
    public static func tanakaHRmax(age: Double) -> Double { 208.0 - 0.7 * age }

    /// The HRmax Effort is scored against: the user's Settings override when set (> 0), else Tanaka from
    /// age, else nil (the scorer's own fallback).
    ///
    /// ONE resolution for every Effort path (F5). The daily pass already resolved it this way, but the live
    /// in-progress recompute on both Today screens used Tanaka unconditionally, so a user with an override
    /// saw the live ring scored against a different HRmax than the stored row — and because
    /// `effectiveEffort` takes the MAX of the two, whichever HRmax happened to be more generous won.
    /// `overrideBpm` is the raw stored override; 0 (the "Auto" setting) or a negative value means unset.
    public static func effortHRmax(overrideBpm: Double?, age: Double) -> Double? {
        if let o = overrideBpm, o > 0 { return o }
        return age > 0 ? tanakaHRmax(age: age) : nil
    }

    /// Minimum workouts carrying a peak HR before `robustObservedHRmax` trusts them.
    public static let robustHRmaxMinWorkouts: Int = 5
    /// Plausible per-workout peak band (bpm). Anything outside is a sensor artefact (a spike from a loose
    /// strap, or a peak that never left the resting range), not evidence about HRmax.
    public static let robustHRmaxPlausible: ClosedRange<Double> = 100...220

    /// A robust OBSERVED HRmax from per-workout PEAK heart rates: the SECOND-highest plausible peak, once
    /// at least `robustHRmaxMinWorkouts` workouts carry one; nil otherwise.
    ///
    /// F7: `estimateHRmax` wants a dense HR history (≥ `hrmaxMinSamples` readings) and takes its 99th
    /// percentile. Handed one peak per workout — a list that almost never reaches 600 entries — it fell
    /// back to Tanaka every time, so VO₂max never saw the wearer's own ceiling. A peak list is a different
    /// kind of evidence and needs a different robust statistic: the single highest peak is the one most
    /// likely to be an artefact, so it is discarded and the runner-up is taken. Pure.
    ///
    /// `minWorkouts` defaults to `robustHRmaxMinWorkouts` (VO₂max's bar). The display HR zones pass a lower
    /// bar (`HRZones.zoneHRmaxMinWorkouts`); it is floored at 2 because the runner-up needs two peaks.
    public static func robustObservedHRmax(workoutPeaks: [Double],
                                           minWorkouts: Int = robustHRmaxMinWorkouts) -> Double? {
        let peaks = workoutPeaks.filter { $0.isFinite && robustHRmaxPlausible.contains($0) }.sorted(by: >)
        guard peaks.count >= max(2, minWorkouts) else { return nil }
        return peaks[1]
    }

    /// Classic 220 − age. Last-resort fallback only.
    public static func defaultMaxHR(age: Int = defaultAge) -> Int { 220 - age }

    /// Linear-interpolated percentile of an already-sorted sequence (numpy-style).
    static func percentile(_ sortedValues: [Double], _ pct: Double) -> Double {
        let n = sortedValues.count
        if n == 0 { return 0 }
        if n == 1 { return sortedValues[0] }
        let position = (pct / 100.0) * Double(n - 1)
        let lower = Int(position)
        let upper = min(lower + 1, n - 1)
        let frac = position - Double(lower)
        return sortedValues[lower] + frac * (sortedValues[upper] - sortedValues[lower])
    }

    /// Estimate a personalized HRmax from a trailing HR series.
    /// Returns (hrmax bpm, source) where source ∈ {"observed", "tanaka", "unknown"}.
    public static func estimateHRmax(_ hrHistory: [Double], age: Double?) -> (Double, String) {
        let n = hrHistory.count
        let tanaka = age.map { tanakaHRmax(age: $0) }

        if n >= hrmaxMinSamples {
            let observed = percentile(hrHistory.sorted(), hrmaxPercentile)
            guard let t = tanaka else { return (observed, "observed") }
            return observed >= t ? (observed, "observed") : (t, "tanaka")
        }
        if let t = tanaka { return (t, "tanaka") }
        return (0.0, "unknown")
    }

    // MARK: - Karvonen %HRR (Banister) and Edwards %HRmax zone weight

    /// Karvonen %HRR, clamped [0, 100].
    static func pctHRR(_ bpm: Double, restingHR: Double, hrReserve: Double) -> Double {
        let pct = (bpm - restingHR) / hrReserve * 100.0
        if pct < 0 { return 0 }
        if pct > 100 { return 100 }
        return pct
    }

    /// Edwards 5-zone weight (0–5) from %HRmax (O6).
    ///
    /// THE SIGNATURE IS KEPT (restingHR, hrReserve) so every caller — TRIMP, the per-bout zone breakdown,
    /// the tests — compiles unchanged; HRmax is recovered as restingHR + hrReserve. The resting HR therefore
    /// cancels out: under Edwards it no longer moves a sample's zone. A non-positive HRmax scores 0.
    static func zoneWeight(_ bpm: Double, restingHR: Double, hrReserve: Double) -> Int {
        let hrMax = restingHR + hrReserve
        guard hrMax > 0 else { return 0 }
        let pct = bpm / hrMax * 100.0
        for (threshold, weight) in edwardsZones where pct >= threshold { return weight }
        return 0
    }

    /// The PRE-O6 band table: the same 50/60/70/80/90 cut-offs applied to Karvonen %HRR (unclamped).
    ///
    /// NOT a TRIMP weight any more. Kept ONLY for WorkoutDetector's z2+ qualification gate, whose
    /// `minIntensityZ2Plus` threshold was tuned against these bands (#148) — moving the gate to %HRmax
    /// would lower "zone 2" from ~132 to ~112 bpm and start detecting every brisk walk as a workout,
    /// which is a detection change the Effort-weighting fix was never meant to make.
    static func karvonenBand(_ bpm: Double, restingHR: Double, hrReserve: Double) -> Int {
        guard hrReserve > 0 else { return 0 }
        let pct = (bpm - restingHR) / hrReserve * 100.0
        for (threshold, weight) in edwardsZones where pct >= threshold { return weight }
        return 0
    }

    // MARK: - Day-integral motion gate (E1)

    /// Which minutes of a day the wearer was MOVING, from the wrist accelerometer.
    ///
    /// Minute buckets are floored epoch minutes (`ts / 60`) — no timezone needed, a minute is a minute.
    /// `covered` holds every minute that had ANY gravity; `moving` the subset where the wearer moved. The
    /// split matters: a minute with no gravity at all is UNKNOWN, not still, and is credited like a day with
    /// no motion information (`unknownMotionZone1Weight`) rather than zeroed.
    public struct MotionMinutes: Sendable, Hashable {
        public let moving: Set<Int>
        public let covered: Set<Int>
        public init(moving: Set<Int>, covered: Set<Int>) {
            self.moving = moving
            // A moving minute is by definition a covered one; fold it in so a hand-built value cannot mark
            // a minute moving and unknown at once.
            self.covered = covered.union(moving)
        }
    }

    /// How zone-1 samples are credited in the Edwards integral.
    ///
    /// E1 — WHY. Since O6 the Edwards zones sit on %HRmax, so zone 1 starts at 50 % HRmax (~94 bpm at age
    /// 30). A seated, caffeinated, talking body sits there for hours, and integrated over a WHOLE DAY those
    /// hours scored an ordinary desk day at ~43–58/100 (≈ 9–12 on WHOOP's 0–21) where WHOOP puts a rest day
    /// at ~5–8. Zone 1 is "light activity" — it should pay for light ACTIVITY, not for sitting at a slightly
    /// elevated HR. Zones 2+ are never gated: nobody sits at 60 % HRmax.
    public enum Zone1Gate: Sendable, Hashable {
        /// Zone 1 counts in full wherever it occurs — the pre-E1 recipe. The DEFAULT, and what every
        /// per-bout / workout Effort uses: a detected bout IS the movement, so gating it is meaningless.
        case ungated
        /// A whole-DAY integral: zone 1 counts in full only in `moving` minutes, not at all in covered
        /// still minutes, and at `unknownMotionZone1Weight` where there is no motion information (nil, or a
        /// minute outside `covered`).
        case day(MotionMinutes?)
    }

    /// Zone-1 credit when a day integral has no motion information for a sample. Half: without the
    /// accelerometer we cannot tell a stroll from a desk, and splitting the difference is the least wrong
    /// answer either way (a desk day loses half its phantom load; a walk day keeps half its real one).
    public static let unknownMotionZone1Weight: Double = 0.5

    /// Fraction of a minute's gravity records that must clear `WorkoutDetector.motionThreshold` for the
    /// minute to count as MOVING. The same 0.30 as `DaytimeStress.activityMaskFraction`, the codebase's
    /// other "was this span ambulatory" gate, so Effort and Stress agree on what moving means.
    public static let movingMinuteFraction: Double = 0.30

    /// Build the moving-minute set from a day's gravity — the SAME activity series and walk floor
    /// DaytimeStress's motion gate uses (`WorkoutDetector.activitySeries` + `motionThreshold`).
    ///
    /// - Parameters:
    ///   - gravity: the day's wrist gravity samples (any order).
    ///   - bouts: optional detected workout windows (epoch s, inclusive). Every minute they touch is marked
    ///     moving, so a stationary-bike or rowing bout the wrist barely registers still pays zone 1.
    /// - Returns: nil when there is neither gravity nor a bout — "no motion information", which the scorer
    ///   credits at `unknownMotionZone1Weight`. Pure.
    public static func movingMinutes(gravity: [GravitySample],
                                     bouts: [(start: Int, end: Int)] = []) -> MotionMinutes? {
        if gravity.isEmpty && bouts.isEmpty { return nil }
        var counts: [Int: (active: Int, total: Int)] = [:]
        for p in WorkoutDetector.activitySeries(gravity) {
            let m = minuteBucket(p.ts)
            var e = counts[m] ?? (active: 0, total: 0)
            e.total += 1
            if p.intensity > WorkoutDetector.motionThreshold { e.active += 1 }
            counts[m] = e
        }
        var moving = Set<Int>()
        var covered = Set<Int>()
        for (m, e) in counts where e.total > 0 {
            covered.insert(m)
            if Double(e.active) / Double(e.total) >= movingMinuteFraction { moving.insert(m) }
        }
        for b in bouts where b.end >= b.start {
            for m in minuteBucket(b.start)...minuteBucket(b.end) { moving.insert(m) }
        }
        return MotionMinutes(moving: moving, covered: covered)
    }

    /// Floored epoch minute (correct for negative timestamps too).
    static func minuteBucket(_ ts: Int) -> Int {
        ts >= 0 ? ts / 60 : -((-ts + 59) / 60)
    }

    /// The zone-1 multiplier for a sample at `ts` under `gate`. Always 1 for `.ungated`.
    static func zone1Credit(_ gate: Zone1Gate, ts: Int) -> Double {
        switch gate {
        case .ungated:
            return 1.0
        case .day(let motion):
            guard let motion else { return unknownMotionZone1Weight }
            let m = minuteBucket(ts)
            if motion.moving.contains(m) { return 1.0 }
            if motion.covered.contains(m) { return 0.0 }
            return unknownMotionZone1Weight
        }
    }

    // MARK: - TRIMP accumulation

    /// Longest span (minutes) a single reading may be credited with. A wear or connection dropout leaves a
    /// gap with no data in it; without a ceiling the last reading before the gap would be credited with the
    /// whole of it, so one sample in zone 5 could invent hours of effort. 2 min is 4x the sparsest real
    /// cadence we know of (the 5/MG's ~30 s, see `minSparseReadings`), so no genuine cadence is truncated.
    public static let maxSampleGapMin: Double = 2.0

    /// The one Effort figure every read-out on Today must show (#1001).
    ///
    /// Effort has two sources. `stored` is the daily row, rewritten only when the heavy daily pass runs.
    /// `live` is today's in-progress recompute over the raw HR stream (local midnight → now), which
    /// exists precisely because the stored row lags — early in the day it still holds yesterday's Effort
    /// or a stale 0.0 (#402). Past days have no live value and use the row.
    ///
    /// Taking the MAX rather than preferring `live` is not a tie-break: Effort accrues over a day and
    /// must never visibly DROP. The live recompute can UNDER-read when today's HR is sparse, or when a
    /// logged workout's load is not in the raw stream — a 5/MG user who trained in the morning had a real
    /// 38.3 replaced by a live 0 (#489/#506). Flooring at what is already earned is what stops that.
    ///
    /// Shared so the hero ring, the Key Metrics tile and the chart's edge badge cannot drift apart: they
    /// each resolved Effort themselves, and only the ring knew about `live`, so an active morning showed
    /// 2.3 on the ring and 0.5 in the other two until the daily pass caught up (#1001).
    public static func effectiveEffort(live: Double?, stored: Double?) -> Double? {
        guard let live else { return stored }
        guard let stored else { return live }
        if live == 0.0 && stored == 0.0 { return 0.0 }
        return Swift.max(live, stored)
    }

    /// The app's OWN Effort (0–100) for a day, resolved the ONE way every surface must resolve it — the
    /// Today hero ring, the Key Metrics tile, the Effort detail screen and the lock-screen widget.
    ///
    /// The stored figure is the COMPUTED lane (`computed`, the app's own row) first and the merged row
    /// (`merged`) only without one; `live` (today's in-progress recompute, nil for a past day) goes over it
    /// through `effectiveEffort`'s never-drop max. Returns nil when a zero the strap did not earn should
    /// yield to WHOOP's own strain for that day (`cloudStrain21`, that day's own cloud row, never a carried
    /// one) — the caller then shows WHOOP's figure instead.
    ///
    /// Each surface used to spell this out itself, and the Effort detail read only the merged row: no live
    /// value, no computed-lane precedence. So the tile and the screen it opens showed two numbers for the
    /// same day at the same moment.
    public static func resolvedOwnEffort(live: Double?, computed: Double?, merged: Double?,
                                         cloudStrain21: Double?) -> Double? {
        let own = effectiveEffort(live: live, stored: computed ?? merged)
        if let own, own < 0.5, let cloud = cloudStrain21, cloud > 0 { return nil }
        return own
    }

    /// Infer per-sample duration (minutes) from the first two timestamps. Falls
    /// back to 1 s when fewer than two samples or coincident timestamps.
    ///
    /// No production caller remains — TRIMP uses `sampleDurationsMinutes` (#950). Kept ONLY so the
    /// uniform-identity regression test can compare the new accumulation against the SHIPPED old formula
    /// rather than a reimplementation of it. Delete it if that test ever goes.
    static func sampleDurationMinutes(_ hr: [HRSample]) -> Double {
        guard hr.count >= 2 else { return fallbackSampleMin }
        let deltaS = abs(Double(hr[1].ts - hr[0].ts))
        return deltaS > 0 ? deltaS / 60.0 : fallbackSampleMin
    }

    /// Per-sample durations (minutes): each reading covers the gap to the NEXT one, clamped to
    /// `maxSampleGapMin`; the last reuses the gap before it.
    ///
    /// #950: TRIMP used to take ONE duration inferred from the first two timestamps and multiply the whole
    /// zone-weight sum by it. NOOP's HR stream is not uniformly spaced — live Bluetooth arrives ~1 s apart,
    /// banked 5/MG history ~30 s, and dropouts leave larger holes — so whichever gap happened to be first
    /// set the scale for the entire window. Worse, a workout window and the day that contains it start at
    /// different samples, so they picked different factors and the two Effort numbers stopped being
    /// comparable, which is what the report was about.
    ///
    /// For a UNIFORMLY spaced series every gap is the same, so this returns the old value for every sample
    /// and the resulting TRIMP is unchanged — which is why no existing test moves. Byte-parity twin of
    /// Kotlin `sampleDurationsMinutes`.
    static func sampleDurationsMinutes(_ hr: [HRSample]) -> [Double] {
        if hr.isEmpty { return [] }
        if hr.count == 1 { return [fallbackSampleMin] }
        var out: [Double] = []
        out.reserveCapacity(hr.count)
        for i in 0..<(hr.count - 1) {
            let deltaS = abs(Double(hr[i + 1].ts - hr[i].ts))
            let minutes = deltaS > 0 ? deltaS / 60.0 : fallbackSampleMin
            out.append(min(minutes, maxSampleGapMin))
        }
        out.append(out[out.count - 1])   // the final reading has no successor; reuse the gap before it
        return out
    }

    /// - Parameter zone1Gate: E1 — how zone-1 samples are credited. `.ungated` (the default) is the original
    ///   recipe, byte-identical for every existing caller; zones 2+ are never touched by the gate.
    static func edwardsTRIMP(_ hr: [HRSample], restingHR: Double, hrReserve: Double,
                             durations: [Double], zone1Gate: Zone1Gate = .ungated) -> Double {
        var acc = 0.0
        for i in hr.indices {
            acc += edwardsSampleTRIMP(hr[i], restingHR: restingHR, hrReserve: hrReserve,
                                      duration: durations[i], zone1Gate: zone1Gate)
        }
        return acc
    }

    /// One sample's Edwards contribution. Shared by `edwardsTRIMP` and `WorkoutStrainAccumulator`, so the
    /// incremental live-workout sum adds the very same per-sample terms in the very same order.
    static func edwardsSampleTRIMP(_ s: HRSample, restingHR: Double, hrReserve: Double,
                                   duration: Double, zone1Gate: Zone1Gate) -> Double {
        let w = zoneWeight(Double(s.bpm), restingHR: restingHR, hrReserve: hrReserve)
        if w == 1 { return zone1Credit(zone1Gate, ts: s.ts) * duration }
        return Double(w) * duration
    }

    /// - Parameter floorRatePerMinute: per-minute rate treated as "no effort" and subtracted from EVERY
    ///   sample, floored at zero (#1624). Zero — the default — is the original, unfloored Banister recipe,
    ///   so every existing caller and test is byte-identical. Pass `banisterBaselineRatePerMinute` to
    ///   score the excess over a sedentary day, which is what the daily scorer does.
    ///
    ///   Per SAMPLE, never as one lump off the total: a day quieter than the floor would otherwise run a
    ///   deficit that eats into real work done on top, and 90 minutes at 35% HRR inside an otherwise still
    ///   day would net negative and clamp to zero — erasing exactly the intermittent effort this recipe
    ///   exists to capture.
    static func banisterTRIMP(_ hr: [HRSample], restingHR: Double, hrReserve: Double,
                              durations: [Double], b: Double,
                              floorRatePerMinute: Double = 0.0) -> Double {
        var acc = 0.0
        for i in hr.indices {
            if let t = banisterSampleTRIMP(hr[i], restingHR: restingHR, hrReserve: hrReserve,
                                           duration: durations[i], b: b,
                                           floorRatePerMinute: floorRatePerMinute) {
                acc += t
            }
        }
        return acc
    }

    /// One sample's Banister contribution, nil when it sits at or below resting (x ≤ 0) and adds nothing.
    /// Shared with `WorkoutStrainAccumulator` for the same reason as `edwardsSampleTRIMP`.
    static func banisterSampleTRIMP(_ s: HRSample, restingHR: Double, hrReserve: Double,
                                    duration: Double, b: Double, floorRatePerMinute: Double) -> Double? {
        let x = pctHRR(Double(s.bpm), restingHR: restingHR, hrReserve: hrReserve) / 100.0
        guard x > 0 else { return nil }
        let rate = x * banisterScale * exp(b * x)
        return duration * max(rate - floorRatePerMinute, 0.0)
    }

    // MARK: - Logarithmic map

    /// Map accumulated TRIMP onto [0, 100] via 100 × ln(TRIMP+1) / ln(D), 2 dp.
    /// TRIMP ≤ 0 → 0, and D ≤ 1 (or NaN) → 0, being outside the map's domain. The output is
    /// unbounded as D → 1⁺ — an upper clamp is tracked separately.
    ///
    /// The default D is **Edwards'**. A Banister TRIMP passed here without an explicit denominator is
    /// scored against the wrong ceiling and reads low — prefer `strain(…)`, which resolves the
    /// method's own denominator, or pass `logMapDenominator(method:sex:)` yourself. (#1545)
    public static func trimpToStrain(_ trimp: Double, denominator: Double = strainDenominator) -> Double {
        if trimp <= 0 { return 0 }
        // D ≤ 1 (and NaN) is outside the map's domain: ln(1) = 0 divides to ±∞, ln(D) < 0 below 1
        // flips the sign, and ln(D) is NaN at or below 0. Out-of-domain D is no score, like
        // TRIMP ≤ 0 — before this guard D = 1 returned +Inf here and a saturated 9.2e16 on Android
        // for the same input (the denominator-domain fix). The default 7201 is unaffected.
        guard denominator > 1 else { return 0 }
        let value = maxStrain * log(trimp + 1.0) / log(denominator)
        return (value * 100).rounded() / 100
    }

    // MARK: - Denominator calibration

    /// Calibrate D from (TRIMP, reference_strain) pairs via the through-origin
    /// least-squares line: ln(D) = maxStrain × Σ(x²) / Σ(xy), x = ln(TRIMP+1).
    /// (reference_strain pairs must be on the same 0–maxStrain axis as the output.)
    /// Throws when fewer than 2 usable pairs (TRIMP>0, strain>0) or degenerate.
    public static func fitStrainDenominator(_ pairs: [(trimp: Double, strain: Double)]) throws -> Double {
        let usable = pairs.filter { $0.trimp > 0 && $0.strain > 0 }
        guard usable.count >= 2 else { throw StrainError.tooFewPairs }
        var sumXX = 0.0, sumXY = 0.0
        for (trimp, strain) in usable {
            let x = log(trimp + 1.0)
            sumXX += x * x
            sumXY += x * strain
        }
        guard sumXY > 0 && sumXX > 0 else { throw StrainError.degenerate }
        return exp(maxStrain * sumXX / sumXY)
    }

    public enum StrainError: Error, Equatable, Sendable {
        case tooFewPairs
        case degenerate
    }

    // MARK: - Public API

    /// Cardiovascular strain / "Effort" (0–100) from an HR series. APPROXIMATE.
    ///
    /// Returns nil when there isn't yet enough data to trust the number — fewer than
    /// `minReadings` samples AND less than `minSpanSeconds` of HR coverage (the sparse-strap
    /// path, #482) — or when maxHR ≤ restingHR (invalid HRR).
    ///
    /// - Parameters:
    ///   - hr: time-ordered `[HRSample]`.
    ///   - maxHR: HRmax (bpm). Defaults to 220 − defaultAge when nil.
    ///   - restingHR: resting HR (bpm) for the HRR denominator (default 60).
    ///   - method: `.edwards` (default) or `.banister`.
    ///   - sex: "male"/"female" — selects the Banister coefficient (ignored by Edwards).
    ///   - denominator: log-map D. `nil` (the default) resolves to the denominator that BELONGS to
    ///     `method` — Edwards' 7201, or Banister's sex-dependent ceiling. Pass a value only to override.
    ///   - zone1Gate: E1 — `.ungated` (the default: per-bout / workout Effort, unchanged) or `.day(motion)`
    ///     for a whole-DAY integral, where zone 1 only pays while moving (`movingMinutes(gravity:bouts:)`)
    ///     and at half credit when `motion` is nil. Edwards only: Banister already nets a sedentary floor
    ///     out of every sample (#1624), so it ignores the gate.
    public static func strain(_ hr: [HRSample],
                              maxHR: Double? = nil,
                              restingHR: Double = defaultRestingHR,
                              method: Method = .edwards,
                              sex: String = "male",
                              denominator: Double? = nil,
                              // Optional diagnostic sink. Nil by default and the line is built ONLY when
                              // one is supplied, so a pass nobody is watching pays nothing.
                              //
                              // Supplying one BYPASSES the memo — see the guard below. Without that the
                              // line would usually never appear, because the Today view has already cached
                              // the day at live-HR tick rate before the scoring pass asks.
                              diag: ((String) -> Void)? = nil,
                              day: String = "",
                              zone1Gate: Zone1Gate = .ungated) -> Double? {
        // Resolve BEFORE the memo key is built, or a Banister request would be cached under Edwards'
        // denominator and a later Edwards request could collide with it.
        let resolvedDenominator = denominator ?? logMapDenominator(method: method, sex: sex)
        // v7.0.2 perf (#707): TRIMP integrates over the day's HR stream; called once per day in the post-sync
        // scoring loop AND from the Today view (which re-reads on each live-HR tick). Memoize on the HR
        // fingerprint + every scalar that steers the score, so an identical re-request is a lookup. The
        // result is a single `Double?`; the HR array is not retained.
        let key = StrainKey(
            hr: StreamFingerprint.of(hr, ts: { $0.ts }, quant: { Int($0.bpm) }),
            maxHR: maxHR, restingHR: restingHR, method: method,
            sexF: sex.lowercased().hasPrefix("f"), denom: resolvedDenominator,
            // Banister ignores the gate, so fold it away there: one cache entry per day, not per gate.
            gate: method == .edwards ? zone1Gate : .ungated)
        // A diagnostic request BYPASSES the memo, and must. The Today view re-reads this on every
        // live-HR tick with no sink, so by the time the scoring pass asks with one the answer is already
        // cached — and a cache hit never reaches the code that emits, so the line would simply never
        // appear. Recomputing one day per pass to be able to report it is the trade, and it is a cheap
        // one. Kotlin has no memo here and always emits; this keeps the two behaving the same.
        guard diag == nil else {
            return strainUncached(hr, maxHR: maxHR, restingHR: restingHR, method: method, sex: sex,
                                  denominator: resolvedDenominator, diag: diag, day: day,
                                  zone1Gate: zone1Gate)
        }
        return strainCache.value(key) {
            strainUncached(hr, maxHR: maxHR, restingHR: restingHR, method: method, sex: sex,
                           denominator: resolvedDenominator, diag: nil, day: day, zone1Gate: zone1Gate)
        }
    }

    /// One line naming what an Effort score was computed FROM, or why it could not be computed.
    ///
    /// The gap this closes: `strain` is the only score in the app with no trace at all. WorkoutDetector,
    /// SleepStager and both engines each emit a funnel; the number on the Today hero ring emitted nothing,
    /// so a log could not distinguish "measured, and the day was genuinely calm" from "could not measure".
    /// A reader looking for the latter finds `workout detect`, which is WORKOUT-BOUT detection and answers
    /// a different question — a confusion that has already produced one wrong diagnosis.
    ///
    /// `enough` is the `strain` gate spelled out: dense (>= minReadings) OR sparse-but-sustained. `trimp`
    /// and `strain` are absent when the gate refused, which is exactly the case a bare 0 hides.
    /// Byte-identical to the Kotlin `StrainScorer.scoreFunnelLine`.
    public static func scoreFunnelLine(day: String, hrSamples: Int, enough: Bool,
                                       maxHR: Double, maxHRProvided: Bool, restingHR: Double,
                                       method: Method, trimp: Double?, strain: Double?) -> String {
        func r1(_ v: Double) -> String { String(format: "%.1f", v) }
        // Built by appending rather than as one `+` chain. A chain of interpolated segments is a single
        // expression, and this one blew the type-checker's budget on the first attempt — the same failure
        // that took the iOS build down in #1767. Statements give the solver one small problem at a time.
        let src: String = maxHRProvided ? "provided" : "default"
        let trimpText: String = trimp.map(r1) ?? "n/a"
        let strainText: String = strain.map(r1) ?? "n/a"
        var out = "effort score day=\(day) hr=\(hrSamples) enough=\(enough)"
        out += " hrMax=\(r1(maxHR))(\(src))"
        out += " rhr=\(r1(restingHR)) reserve=\(r1(maxHR - restingHR))"
        // Method carries no raw value here; interpolating the case yields "edwards"/"banister", which
        // is exactly what Kotlin's `method.name.lowercase()` produces. The two lines must match byte for
        // byte, so this is the one spelling that keeps them equal.
        out += " method=\(method)"
        out += " trimp=\(trimpText) strain=\(strainText)"
        return out
    }

    /// Key folds `sex` to the single bit the recipe reads (`hasPrefix("f")`) so "female"/"f"/"F" all hit.
    private struct StrainKey: Hashable {
        let hr: StreamFingerprint
        let maxHR: Double?; let restingHR: Double; let method: Method
        let sexF: Bool; let denom: Double
        let gate: Zone1Gate
    }
    private static let strainCache = AnalyticsMemoCache<StrainKey, Double?>(capacity: 48)

    private static func strainUncached(_ hr: [HRSample], maxHR: Double?, restingHR: Double,
                                       method: Method, sex: String, denominator: Double,
                                       diag: ((String) -> Void)? = nil, day: String = "",
                                       zone1Gate: Zone1Gate = .ungated) -> Double? {
        let effMax = maxHR ?? Double(defaultMaxHR())
        // Enough data to trust the score: a dense stream (≥ minReadings) OR a sparse-but-sustained
        // one spanning ≥ minSpanSeconds with a sample floor (#482 — the 5/MG's ~30 s HR cadence).
        let enoughData: Bool
        if hr.count >= minReadings {
            enoughData = true
        } else if hr.count >= minSparseReadings {
            let tss = hr.map { $0.ts }
            enoughData = ((tss.max() ?? 0) - (tss.min() ?? 0)) >= minSpanSeconds
        } else {
            enoughData = false
        }
        if !enoughData || effMax <= restingHR {
            // The refusal is the half a bare number cannot show: nil here and 0.0 on a calm day look
            // identical on the ring, and only one of them is a measurement.
            diag?(scoreFunnelLine(day: day, hrSamples: hr.count, enough: enoughData, maxHR: effMax,
                                  maxHRProvided: maxHR != nil, restingHR: restingHR, method: method,
                                  trimp: nil, strain: nil))
            return nil
        }

        let durations = sampleDurationsMinutes(hr)
        let hrReserve = effMax - restingHR

        let trimp: Double
        switch method {
        case .banister:
            let b = sex.lowercased().hasPrefix("f") ? banisterBWomen : banisterBMen
            // Excess over the sedentary baseline for the SAME span, floored at zero. Without this a desk
            // day scores ~45 on a 0-100 axis whose bottom is supposed to be no exertion (#1624).
            trimp = banisterTRIMP(hr, restingHR: restingHR, hrReserve: hrReserve,
                                  durations: durations, b: b,
                                  floorRatePerMinute: banisterBaselineRatePerMinute(b: b))
        case .edwards:
            trimp = edwardsTRIMP(hr, restingHR: restingHR, hrReserve: hrReserve,
                                 durations: durations, zone1Gate: zone1Gate)
        }
        let scored = trimpToStrain(trimp, denominator: denominator)
        diag?(scoreFunnelLine(day: day, hrSamples: hr.count, enough: enoughData, maxHR: effMax,
                              maxHRProvided: maxHR != nil, restingHR: restingHR, method: method,
                              trimp: trimp, strain: scored))
        return scored
    }
}

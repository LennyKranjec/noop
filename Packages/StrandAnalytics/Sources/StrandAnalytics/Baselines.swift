import Foundation

// Baselines.swift — personal rolling baselines per nightly metric.
//
// Ported from server/ingest/app/analysis/baselines.py.
//
// Two paths are provided:
//   1. Winsorized EWMA (the production model): robust, recency-weighted center
//      with an EWMA-of-absolute-deviation spread tracker, cold-start gating, hard
//      outlier rejection, and Winsor clamping. This is `update`/`foldHistory`.
//   2. Trailing-window mean/SD (the task's "trailing 30-day mean/SD"): a simple,
//      auditable rolling mean and sample SD over the trailing N valid nights.
//      This is `rollingMeanSD`. Useful for explainability and cross-checking.
//
// Both produce a `BaselineState` so RecoveryScorer can consume either uniformly.

/// Per-metric configuration for the baseline model.
public struct MetricCfg: Equatable, Sendable {
    public let minVal: Double       // physiological lower bound (hard reject below)
    public let maxVal: Double       // physiological upper bound (hard reject above)
    public let floorSpread: Double  // σ_floor: minimum dispersion
    public let halfLifeB: Double    // baseline-center half-life (nights)
    public let halfLifeS: Double    // spread half-life (nights, slower than center)
    /// COLD-START SPREAD PRIOR, as a coefficient of variation (Gaussian σ / centre), or nil to keep the
    /// plain EWMA spread from the first night. When set, a young baseline (fewer than
    /// `Baselines.coldStartNights` valid nights) takes its spread from the SAMPLE of the nights seen so
    /// far, shrunk toward `coldStartPriorCV × centre`, and only then hands over to the EWMA. See
    /// `Baselines.coldStartSpread`.
    public let coldStartPriorCV: Double?
    /// COLD-START SPREAD PRIOR as an ABSOLUTE Gaussian σ in the cfg's own units, or nil. For a cfg folded
    /// in the LOG domain (E6, `hrv_ln`) a coefficient of variation IS an absolute σ — 12 % night-to-night
    /// CV is σ ≈ 0.12 in ln units whatever the centre — so `coldStartPriorCV × centre` would be wrong
    /// there. Used only when `coldStartPriorCV` is nil. Same cold-start path otherwise.
    public let coldStartPriorSigma: Double?

    public init(minVal: Double, maxVal: Double, floorSpread: Double,
                halfLifeB: Double, halfLifeS: Double, coldStartPriorCV: Double? = nil,
                coldStartPriorSigma: Double? = nil) {
        self.minVal = minVal
        self.maxVal = maxVal
        self.floorSpread = floorSpread
        self.halfLifeB = halfLifeB
        self.halfLifeS = halfLifeS
        self.coldStartPriorCV = coldStartPriorCV
        self.coldStartPriorSigma = coldStartPriorSigma
    }
}

/// Baseline status flags (cold-start → trusted → stale).
public enum BaselineStatus: String, Equatable, Sendable {
    case calibrating  // fewer than MIN_NIGHTS_SEED valid nights; no score yet
    case provisional  // between seed and trust thresholds; usable, higher uncertainty
    case trusted      // at least MIN_NIGHTS_TRUST valid nights
    case stale        // usable but no update for > STALE_DAYS nights
}

/// Immutable snapshot of a personal baseline for one metric after N nights.
public struct BaselineState: Equatable, Sendable {
    /// Robust EWMA center (the personal "mean").
    public let baseline: Double
    /// EWMA of absolute deviations, floored at cfg.floorSpread (during a cfg's cold start: the
    /// prior-shrunk SAMPLE abs-dev, see `Baselines.coldStartSpread`). Multiply by 1.253 to approximate
    /// Gaussian σ.
    public let spread: Double
    /// Count of valid nights contributing to the state.
    public let nValid: Int
    /// Consecutive nights with no valid value (staleness tracking).
    public let nightsSinceUpdate: Int
    /// Cold-start / staleness status.
    public let status: BaselineStatus
    /// The raw valid nights folded so far WHILE the baseline is in its sample-spread cold start (only
    /// for a cfg with `coldStartPriorCV`; empty otherwise, and emptied at the hand-over to the EWMA).
    /// At most `Baselines.coldStartNights` values, so the state stays small. A state rebuilt without it
    /// (count != nValid) simply continues on the EWMA spread.
    public let coldStartSample: [Double]

    public init(baseline: Double, spread: Double, nValid: Int,
                nightsSinceUpdate: Int, status: BaselineStatus,
                coldStartSample: [Double] = []) {
        self.baseline = baseline
        self.spread = spread
        self.nValid = nValid
        self.nightsSinceUpdate = nightsSinceUpdate
        self.status = status
        self.coldStartSample = coldStartSample
    }

    /// True iff fully trusted (not calibrating or stale).
    public var trusted: Bool { status == .trusted }
    /// True iff at least provisionally usable (nValid ≥ MIN_NIGHTS_SEED).
    public var usable: Bool { status == .provisional || status == .trusted }
}

/// Three forms of deviation from a personal baseline.
public struct Deviation: Equatable, Sendable {
    /// Robust z-score: (value − baseline) / (1.253 × spread).
    public let z: Double
    /// Signed physical-units delta: value − baseline.
    public let delta: Double
    /// Fractional deviation: value / baseline − 1.
    public let ratio: Double
    /// True iff |z| ≤ 1.0.
    public let inNormalRange: Bool

    public init(z: Double, delta: Double, ratio: Double, inNormalRange: Bool) {
        self.z = z; self.delta = delta; self.ratio = ratio
        self.inNormalRange = inNormalRange
    }
}

public enum Baselines {

    // MARK: - Constants (baselines.py)

    /// Winsorization clamp: fold only within ±WINSOR_K × spread.
    public static let winsorK: Double = 3.0
    /// Hard-reject gate: drop the night if > HARD_OUTLIER_K × spread away.
    public static let hardOutlierK: Double = 5.0
    /// Minimum valid nights before "provisionally" trusted.
    public static let minNightsSeed: Int = 4
    /// Minimum valid nights before fully trusted.
    public static let minNightsTrust: Int = 14
    /// Missing-night count after which a baseline is marked stale.
    public static let staleDays: Int = 14
    /// How many days a nightly VITAL may be carried forward and still be presented as the "latest"
    /// reading. A carry exists so one missed night doesn't blank a tile — not so a months-old value
    /// reads as tonight's measurement. Past this age the tile must show "—": a silent stale number is
    /// worse than no number, because the reader takes it for a current measurement (which is exactly
    /// what a 14-day-old imported respiratory rate did, surfacing as "Respiratory 15.6" on the Sleep
    /// tab's Night detail with no date beside it). A week comfortably covers a missed night or a
    /// weekend off-strap while staying decisively short of `staleDays`, past which the personal
    /// baseline that judges the value is itself stale. Byte-twin of the Android `vitalCarryDays`.
    public static let vitalCarryDays: Int = 7

    /// The freshest `(day, value)` pair that is still fresh enough to present as "latest", or nil when
    /// the newest one is older than `vitalCarryDays` relative to `todayKey`. Both keys are `yyyy-MM-dd`,
    /// which compares chronologically as a string, so no calendar math (or time zone) is involved —
    /// `points` need only be sorted oldest→newest. Shared by every "latest vital" resolver so the Sleep
    /// tab's Night detail, the Health tab's Vital Signs and the Android twin cannot disagree about when
    /// a carried value has gone stale.
    public static func freshestCarried<T>(_ points: [(day: String, value: T)],
                                          todayKey: String,
                                          carryDays: Int = vitalCarryDays) -> (day: String, value: T)? {
        guard let newest = points.last else { return nil }
        return newest.day >= cutoffKey(todayKey: todayKey, carryDays: carryDays) ? newest : nil
    }

    /// The oldest `yyyy-MM-dd` a carried vital may bear: `todayKey − carryDays` days. The parse, the
    /// calendar and the format all pin UTC, so the arithmetic is pure key math and never shifts a day
    /// under a local time zone or a DST edge. An unparseable key yields `todayKey`, which admits only
    /// today — fail closed, never carry.
    public static func cutoffKey(todayKey: String, carryDays: Int = vitalCarryDays) -> String {
        guard let today = dayKeyFormatter.date(from: todayKey),
              let cutoff = utcCalendar.date(byAdding: .day, value: -carryDays, to: today)
        else { return todayKey }
        return dayKeyFormatter.string(from: cutoff)
    }

    private static let utcCalendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: - Early-life anti-anchoring (Reddit HRV report)
    //
    // The original model seeds the center on the first valid night with spread pinned at the
    // floor, then becomes "usable" at minNightsSeed. If those first few nights read artificially
    // HIGH (a common cold-start artefact), three things compounded to lock the baseline high for
    // ~2-3 weeks: (a) the seed fixed the mean high while spread sat at the floor; (b) the hard
    // outlier gate then REJECTED the user's genuine LOWER nights (a true 54ms vs an anchored ~85ms
    // baseline is >5× the floor spread → "seen but not folded"); (c) the still-tight spread made
    // the z-score hypersensitive, crushing Charge to 1-2.
    //
    // The fix is conservative and principled: during the baseline's EARLY life let reality pull
    // the center down quickly, THEN settle to the normal long-term smoothing.
    //   - Skip the hard-outlier rejection while the baseline is young (nValid below the threshold)
    //     OR while spread is still at the floor — so legitimate lower nights are never discarded
    //     before the spread has had a chance to widen to reflect them.
    //   - Use a faster effective center half-life for the first few nights so it tracks reality in
    //     days, not weeks, before relaxing back to halfLifeB.
    //   - Widen the effective spread used for Winsor clamping during early life so an honest lower
    //     night isn't clamped flat against a floor-tight band.
    // Long-term behaviour (after earlyAdaptNights, once spread has lifted) is byte-identical to
    // before, so the baseline stays smooth and non-jittery once it has settled.

    /// Valid-night count below which the baseline is treated as "young": fast center adaptation
    /// and a suspended hard-outlier gate. Chosen so convergence happens in days, not weeks.
    public static let earlyAdaptNights: Int = 8
    /// Center half-life (nights) used while the baseline is young — much faster than halfLifeB so a
    /// high seed is pulled toward reality within days.
    public static let earlyHalfLifeB: Double = 3.0
    /// Multiplier on spread for the Winsor clamp while young, so an honest lower night isn't clamped
    /// flat against a floor-tight band before the spread has had a chance to widen.
    public static let earlySpreadInflate: Double = 2.5

    // MARK: - Sample-spread cold start (O9)
    //
    // THE PROBLEM: the EWMA spread starts ON the floor and converges with a 21-night half-life, while
    // Charge becomes usable after `minNightsSeed` (4) nights. For HRV that is an abs-dev of 5 ms (σ≈6.3)
    // for weeks, so a wearer whose true night-to-night σ is 12 ms reads roughly 2x z-scores (Charge
    // swinging to the extremes) until the spread catches up.
    //
    // THE FIX: while the baseline is young (nValid < coldStartNights) the spread is the SAMPLE mean
    // absolute deviation of the nights seen so far (bias-corrected by sqrt(n/(n-1)); the same abs-dev
    // units the EWMA keeps), shrunk toward a PRIOR of `cfg.coldStartPriorCV × centre` worth
    // `coldStartPriorNights` pseudo-nights, and floored at `cfg.floorSpread`. The first night is the pure
    // prior; by night 14 the sample carries ~80% of the weight. At the hand-over the EWMA simply
    // continues from that estimate. Only cfgs that set `coldStartPriorCV` (HRV / resting HR /
    // respiration) take this path; every other cfg keeps the plain EWMA spread.

    /// Valid-night count below which a cfg with a `coldStartPriorCV` uses the sample spread. Equal to
    /// `minNightsTrust`, so the EWMA owns the spread exactly when the baseline becomes "trusted".
    public static let coldStartNights: Int = minNightsTrust
    /// Weight of the cold-start prior, in pseudo-nights, against the sample's n−1 degrees of freedom.
    public static let coldStartPriorNights: Double = 3.0

    /// The cold-start spread (internal abs-dev units, floored) for the nights seen so far. Pure.
    ///
    /// spread = max(floor, (k·prior + (n−1)·sampleAbsDev) / (k + n−1)), where
    /// prior = priorCV·|mean| / 1.253 and sampleAbsDev = (1.4826·MAD / 1.253) · sqrt(n/(n−1)).
    ///
    /// E8 — ROBUST. This used the MEAN absolute deviation with hard-outlier rejection still off (the
    /// baseline is young), so ONE artefact night decided the spread: a 150 ms reading among 50s at n = 5
    /// gave ≈ 22 ms, flattening every z for the next two weeks. The sample is now the MEDIAN absolute
    /// deviation (× 1.4826 → Gaussian σ, ÷ 1.253 → the abs-dev units the state keeps), and `update` puts
    /// each night into the sample only after clamping it to the same Winsor band the centre uses.
    public static func coldStartSpread(_ sample: [Double], cfg: MetricCfg, priorCV: Double) -> Double {
        coldStartSpreadCore(sample, cfg: cfg) { mean in priorCV * abs(mean) / 1.253 }
    }

    /// The shared cold-start estimator; `priorAbsDev` maps the sample mean to the prior (abs-dev units).
    static func coldStartSpreadCore(_ sample: [Double], cfg: MetricCfg,
                                    priorAbsDev: (Double) -> Double) -> Double {
        let n = sample.count
        guard n > 0 else { return cfg.floorSpread }
        let mean = sample.reduce(0, +) / Double(n)
        let prior = priorAbsDev(mean)
        guard n >= 2 else { return max(cfg.floorSpread, prior) }
        let centre = median(sample)
        let mad = median(sample.map { abs($0 - centre) })
        let sampleAbsDev = (1.4826 * mad / 1.253) * (Double(n) / Double(n - 1)).squareRoot()
        let k = coldStartPriorNights
        let dof = Double(n - 1)
        return max(cfg.floorSpread, (k * prior + dof * sampleAbsDev) / (k + dof))
    }

    /// Whether a cfg takes the sample-spread cold start at all (either prior form).
    static func hasColdStartPrior(_ cfg: MetricCfg) -> Bool {
        cfg.coldStartPriorCV != nil || cfg.coldStartPriorSigma != nil
    }

    /// The cold-start spread under whichever prior the cfg carries (CV of the centre, else an absolute
    /// σ), or nil for a cfg with no prior.
    static func coldStartSpread(_ sample: [Double], cfg: MetricCfg) -> Double? {
        if let cv = cfg.coldStartPriorCV { return coldStartSpread(sample, cfg: cfg, priorCV: cv) }
        if let sigma = cfg.coldStartPriorSigma {
            return coldStartSpreadCore(sample, cfg: cfg) { _ in sigma / 1.253 }
        }
        return nil
    }

    /// Plain median (mean of the middle two for an even count); 0 for an empty list.
    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let m = s.count / 2
        return s.count % 2 == 0 ? (s[m - 1] + s[m]) / 2 : s[m]
    }

    /// The state for the very first valid night: centre on the value, spread at the floor (or at the
    /// cold-start prior when the cfg has one), and the one-value cold-start sample.
    static func seedState(_ value: Double, cfg: MetricCfg) -> BaselineState {
        guard let spread = coldStartSpread([value], cfg: cfg) else {
            return BaselineState(baseline: value, spread: cfg.floorSpread, nValid: 1,
                                 nightsSinceUpdate: 0, status: .calibrating)
        }
        return BaselineState(baseline: value, spread: spread,
                             nValid: 1, nightsSinceUpdate: 0, status: .calibrating,
                             coldStartSample: [value])
    }

    /// True when the NEXT folded night takes the sample-spread cold-start path (the caller checks the
    /// cfg has a prior): the baseline is still young, and the state carries its full sample. A state
    /// rebuilt without the sample falls back to the EWMA rather than estimating from a partial one.
    static func usesColdStartSpread(_ state: BaselineState) -> Bool {
        state.nValid < coldStartNights && state.coldStartSample.count == state.nValid
    }

    /// UserDefaults key for the manual HRV-baseline recalibration epoch (epoch SECONDS).
    /// 0 / absent = no recalibration. Written by the Settings "Recalibrate HRV baseline" button.
    public static let hrvBaselineEpochKey: String = "noop.hrvBaselineEpoch"

    /// UserDefaults key for the manual RECOVERY-baseline recalibration epoch (epoch SECONDS).
    /// 0 / absent = no recalibration. This is the Charge-wide sibling of `hrvBaselineEpochKey`: HRV is
    /// the dominant Charge driver and re-anchors on its own epoch today, while the resting-HR /
    /// respiration / skin-temp baselines that also feed Charge re-anchor on THIS epoch. The Settings
    /// "Recalibrate Charge baseline" button writes BOTH keys to now (see `recalibrateRecoveryBaselines`)
    /// so the whole Charge build-up restarts cleanly. Same string on iOS UserDefaults + Android prefs.
    public static let recoveryBaselineEpochKey: String = "noop.recoveryBaselineEpoch"

    /// Default per-metric configurations (HRV, resting HR, respiration, skin temp, daily
    /// Effort/strain).
    ///
    /// "strain" backs the RecoveryScorer Activity-Balance / previous-day-Effort term: bounds
    /// match `StrainScorer.maxStrain`'s 0-100 output scale (the Charge/Effort/Rest redesign's
    /// rescale of the historical 0-21 axis). floorSpread is wider than the physiological
    /// metrics above (5.0 vs ~1-2% of range elsewhere) because day-to-day training load is
    /// EXPECTED to swing hard (a rest day vs a hard day is a normal, large delta) — a tight
    /// floor would make the z-score hypersensitive to routine training variation. Same
    /// half-lives as the other metrics for consistency.
    public static let metricCfg: [String: MetricCfg] = [
        //
        // COLD-START PRIORS (coldStartPriorCV): the typical night-to-night σ as a fraction of the centre,
        // used to shrink a young baseline's sample spread (see `coldStartSpread`). HRV 12% (nightly
        // RMSSD CV is commonly ~10-15%); resting HR 5% (~2.5-3 bpm at 55 bpm); respiration 4% (~0.6
        // br/min at 15). For resting HR and respiration the floor usually still wins; HRV is where the
        // old floor-pinned spread (σ≈6.3 ms) roughly doubled the z of a wearer whose true σ is ~12 ms.
        "hrv": MetricCfg(minVal: 5.0, maxVal: 250.0, floorSpread: 5.0,
                         halfLifeB: 14.0, halfLifeS: 21.0, coldStartPriorCV: 0.12),
        "resting_hr": MetricCfg(minVal: 30.0, maxVal: 120.0, floorSpread: 2.0,
                                halfLifeB: 14.0, halfLifeS: 21.0, coldStartPriorCV: 0.05),
        "resp": MetricCfg(minVal: 4.0, maxVal: 40.0, floorSpread: 0.5,
                          halfLifeB: 14.0, halfLifeS: 21.0, coldStartPriorCV: 0.04),
        "skin_temp": MetricCfg(minVal: 20.0, maxVal: 42.0, floorSpread: 0.3,
                               halfLifeB: 14.0, halfLifeS: 21.0),
        "strain": MetricCfg(minVal: 0.0, maxVal: 100.0, floorSpread: 5.0,
                            halfLifeB: 14.0, halfLifeS: 21.0),

        // Readiness HRV baseline, folded in the LOG domain with hard-outlier rejection OFF (RD2 · the
        // window-fold spine mode — see Baselines.update's `rejectHardOutliers`). ReadinessEngine
        // z-scores lnRMSSD (RD1: HRV is right-skewed), so these bounds/floor are in LN(ms) units — NOT
        // the raw-ms "hrv" config above (which the RecoveryScorer folds linearly, untouched).
        // minVal/maxVal = ln(8)/ln(250), the plausible HRV band in ln. floorSpread 0.08 (ln) sits just
        // below a real wearer's own ln-HRV night-to-night spread (~0.10, measured on real WHOOP nights),
        // so personal spread drives the z while an ultra-stable baseline is floored against saturation.
        "readiness_hrv_ln": MetricCfg(minVal: 2.079, maxVal: 5.521, floorSpread: 0.08,
                                      halfLifeB: 14.0, halfLifeS: 21.0),

        // E6 — Charge's HRV baseline in the LOG domain (fold `Baselines.lnHRV(values)`). RMSSD is
        // right-skewed and its night-to-night spread scales with its level, so a z on raw ms makes a
        // 20 % dip worth twice as much to a 40 ms wearer's Charge as to an 80 ms one's. In ln space the
        // same relative move is the same z for everyone. Bounds = ln of the raw "hrv" band (5…250 ms);
        // floorSpread 0.08 ln (≈ 10 % σ, the readiness floor, just under a real wearer's ~0.10); the
        // cold-start prior is the raw cfg's 12 % CV, which in ln units is an ABSOLUTE σ of 0.12. Same
        // half-lives and the same incremental fold (hard outliers rejected once settled) as "hrv".
        "hrv_ln": MetricCfg(minVal: 1.609, maxVal: 5.521, floorSpread: 0.08,
                            halfLifeB: 14.0, halfLifeS: 21.0, coldStartPriorSigma: 0.12),

        // Daytime/waking-hours configs (DaytimeStress baseline-relative mode, added alongside
        // the day-relative default). Distinct from "resting_hr"/"hrv" above, which each fold ONE
        // NIGHTLY value (sleep). These fold ONE DAYTIME aggregate per day into a cross-day
        // PERSONAL baseline, so a caller can hand the resulting BaselineState to
        // `DaytimeStress.analyze(mode: .baselineRelative(hr:rmssd:))` and z-score each waking
        // hour against "how MY days usually run" rather than "how today's own calm hours ran".
        //
        // VALIDATED (26-day Oura-reference correlation, HR-only, r≈0.6): the per-day value to
        // fold for "daytime_hr" is that day's 10th-percentile daytime HR (~65 bpm pooled across
        // the reference set) — NOT the day-relative calmReference's 25th-percentile quartile.
        // The "high stress" cutoff itself is a validated fixed bpm margin over this baseline,
        // NOT this config's floorSpread — see DaytimeStress.baselineRelativeHighMarginBPM.
        // TUNING SEAM: minVal/maxVal/half-life below (and all of "daytime_rmssd" — RMSSD wasn't
        // part of the validated HR-only comparison) are a documented first pass, refinable once
        // an HR+HRV comparison exists. floorSpread is wider than the nightly "hrv" config for
        // RMSSD: daytime RMSSD carries more incidental noise (posture changes, talking, movement
        // between "calm" hours) than overnight recumbent HRV.
        "daytime_hr": MetricCfg(minVal: 35.0, maxVal: 160.0, floorSpread: 3.0,
                                halfLifeB: 14.0, halfLifeS: 21.0),
        "daytime_rmssd": MetricCfg(minVal: 5.0, maxVal: 250.0, floorSpread: 7.0,
                                   halfLifeB: 14.0, halfLifeS: 21.0),
    ]

    /// Convenience accessors for the standard configs.
    public static var hrvCfg: MetricCfg { metricCfg["hrv"]! }
    /// E6: Charge's ln(RMSSD) baseline config — fold `lnHRV(_:)` values with it.
    public static var hrvLnCfg: MetricCfg { metricCfg["hrv_ln"]! }

    /// E6: nightly RMSSD (ms) → ln(RMSSD), for folding with `hrvLnCfg`. A missing or non-positive value
    /// stays missing (skip-and-hold), exactly as the raw fold would treat it. Stored HRV stays in ms; only
    /// the Charge baseline is built in ln space.
    public static func lnHRV(_ values: [Double?]) -> [Double?] {
        values.map { v in v.flatMap { $0 > 0 ? log($0) : nil } }
    }
    public static var restingHRCfg: MetricCfg { metricCfg["resting_hr"]! }
    public static var respCfg: MetricCfg { metricCfg["resp"]! }
    /// Readiness HRV baseline config — folded in the LOG domain (ln ms) with hard-outlier rejection
    /// OFF. See the `readiness_hrv_ln` comment above; distinct from the raw-ms `hrvCfg`.
    public static var readinessHRVLnCfg: MetricCfg { metricCfg["readiness_hrv_ln"]! }
    /// Baseline config for the RecoveryScorer Activity-Balance / previous-day-Effort term.
    public static var strainCfg: MetricCfg { metricCfg["strain"]! }
    /// Personal daytime/waking HR baseline config — see the `daytime_hr` comment above.
    public static var daytimeHRCfg: MetricCfg { metricCfg["daytime_hr"]! }
    /// Personal daytime/waking RMSSD baseline config — see the `daytime_rmssd` comment above.
    public static var daytimeRMSSDCfg: MetricCfg { metricCfg["daytime_rmssd"]! }

    /// Convert a half-life in nights to an EWMA smoothing factor.
    static func lambda(halfLife: Double) -> Double {
        1.0 - pow(0.5, 1.0 / halfLife)
    }

    static func computeStatus(nValid: Int, nightsSinceUpdate: Int) -> BaselineStatus {
        if nightsSinceUpdate > staleDays && nValid >= minNightsSeed { return .stale }
        if nValid < minNightsSeed { return .calibrating }
        if nValid < minNightsTrust { return .provisional }
        return .trusted
    }

    /// #612: calendar days since the newest night that carried a usable HRV reading (the baseline's input),
    /// or nil when there is none / a key can't be parsed. This is DISTINCT from `calibrationNights` (which
    /// counts progress TOWARD a usable baseline) — it measures staleness, so a surface can say "no new nights
    /// from your strap for N days" when the baseline aged out silently instead of only "building your
    /// baseline". Pure and TZ-free (civil-day arithmetic); mirror EXACTLY in the Kotlin twin.
    /// `dayKeys`/`nightlyHrv` are parallel (same night per index); `today` is an ISO `yyyy-MM-dd` key.
    /// Nights the app OBSERVED in the recent window, and how many of them carried no usable HRV.
    ///
    /// Distinct from both neighbours, and the gap between them. `calibrationNights` counts progress
    /// toward a baseline; `nightsSinceNewestValidNight` measures a TOTAL drought and only speaks once it
    /// passes `staleDays`. Neither says anything about the common case: nights arriving, but most of them
    /// carrying nothing. A wearer five days in with three empty nights sits at "2 of 4" with no reason
    /// given, which reads as a stuck counter rather than as missing data — that is the report this exists
    /// to answer.
    ///
    /// Counts only days the app has a row for, so a new install is not charged for nights before it owned
    /// the strap. Pure and TZ-free (civil-day arithmetic); mirror EXACTLY in the Kotlin twin.
    public static func recentHrvCoverage(dayKeys: [String], nightlyHrv: [Double?], today: String,
                                         window: Int = staleDays) -> (observed: Int, missing: Int) {
        guard let t = isoEpochDay(today) else { return (0, 0) }
        var observed = 0, missing = 0
        for i in 0..<Swift.min(dayKeys.count, nightlyHrv.count) {
            guard let d = isoEpochDay(dayKeys[i]), t - d >= 0, t - d < window else { continue }
            observed += 1
            if nightlyHrv[i] == nil { missing += 1 }
        }
        return (observed, missing)
    }

    public static func nightsSinceNewestValidNight(dayKeys: [String], nightlyHrv: [Double?], today: String) -> Int? {
        var newest: String? = nil
        for i in 0..<Swift.min(dayKeys.count, nightlyHrv.count) where nightlyHrv[i] != nil {
            let k = dayKeys[i]
            if newest == nil || k > newest! { newest = k }
        }
        guard let n = newest, let a = isoEpochDay(n), let b = isoEpochDay(today) else { return nil }
        let d = b - a
        return d >= 0 ? d : nil
    }

    /// Days from civil epoch (proleptic Gregorian) for an ISO `yyyy-MM-dd`, or nil if unparseable. TZ-free
    /// (Howard Hinnant's algorithm), so Swift and Kotlin agree bit-for-bit on the day difference.
    static func isoEpochDay(_ iso: String) -> Int? {
        let p = iso.split(separator: "-")
        guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]), m >= 1, m <= 12 else { return nil }
        let yy = m <= 2 ? y - 1 : y
        let era = (yy >= 0 ? yy : yy - 399) / 400
        let yoe = yy - era * 400
        let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    // MARK: - Winsorized EWMA update (production model)

    /// Incorporate one new nightly value into the baseline state.
    ///
    /// - `state == nil`: seed the first night.
    /// - `value == nil` or out-of-range: skip-and-hold (carry forward).
    /// - hard outlier (> HARD_OUTLIER_K × spread): seen but not folded.
    /// - otherwise: Winsorized EWMA center + spread update (the cold-start sample spread while young
    ///   for a cfg with a `coldStartPriorCV`, else EWMA of |value − previous centre|).
    public static func update(_ state: BaselineState?, value: Double?, cfg: MetricCfg,
                              rejectHardOutliers: Bool = true) -> BaselineState {
        let lb = lambda(halfLife: cfg.halfLifeB)
        let ls = lambda(halfLife: cfg.halfLifeS)

        // First night ever.
        guard let state = state else {
            if let v = value, cfg.minVal <= v && v <= cfg.maxVal {
                return seedState(v, cfg: cfg)
            }
            let seed = (cfg.minVal + cfg.maxVal) / 2.0
            return BaselineState(baseline: seed, spread: cfg.floorSpread, nValid: 0,
                                 nightsSinceUpdate: 1, status: .calibrating)
        }

        // Missing night: skip-and-hold.
        guard let value = value else {
            let m = state.nightsSinceUpdate + 1
            return BaselineState(baseline: state.baseline, spread: state.spread,
                                 nValid: state.nValid, nightsSinceUpdate: m,
                                 status: computeStatus(nValid: state.nValid, nightsSinceUpdate: m),
                                 coldStartSample: state.coldStartSample)
        }

        // Step 0: sanity gate — physiologically implausible → skip-and-hold.
        if !(cfg.minVal <= value && value <= cfg.maxVal) {
            let m = state.nightsSinceUpdate + 1
            return BaselineState(baseline: state.baseline, spread: state.spread,
                                 nValid: state.nValid, nightsSinceUpdate: m,
                                 status: computeStatus(nValid: state.nValid, nightsSinceUpdate: m),
                                 coldStartSample: state.coldStartSample)
        }

        // Is the baseline still "young"? While young we adapt faster and suspend the hard-outlier
        // gate so genuine lower nights are never discarded before the spread reflects them. Tied to
        // the valid-night count (NOT spread): a long flat history is settled even though its spread
        // never lifted off the floor, and must still reject a wild one-off outlier.
        let isYoung = state.nValid < earlyAdaptNights

        // Hard outlier rejection (only once seeded AND no longer young): seen, but not folded.
        // Suspending this during early life is the core anti-anchoring fix — a high seed with a
        // floor-tight spread would otherwise reject the user's real, lower readings as "outliers"
        // (a true 54ms vs an anchored ~90ms baseline is >5× the floor spread).
        //
        // `rejectHardOutliers` (default true) can turn this OFF for a TRAILING-WINDOW re-fold — where
        // the same 30-night window is re-folded every call and a *recent sustained* shift lands at the
        // window's end (past the young grace period), so rejection would discard a real new normal as a
        // string of "outliers" (readiness's device-swap / supplement-onset failure mode). With it off,
        // the Winsorization below STILL damps a single freak night (clamped to ±winsorK·spread rather
        // than folded raw) — but a sustained shift is followed instead of rejected, because each night
        // nudges the center and widens the spread until the new level is no longer an outlier. This is
        // exactly the incremental-fold (reject on, RecoveryScorer) vs window-fold (reject off, Readiness)
        // distinction; validated on real HRV history (see ReadinessEngine's RD2 note).
        if rejectHardOutliers && state.nValid >= minNightsSeed && !isYoung {
            let dev = abs(value - state.baseline)
            if dev > hardOutlierK * state.spread {
                return BaselineState(baseline: state.baseline, spread: state.spread,
                                     nValid: state.nValid, nightsSinceUpdate: 0,
                                     status: computeStatus(nValid: state.nValid, nightsSinceUpdate: 0),
                                     coldStartSample: state.coldStartSample)
            }
        }

        // First real value after a None-placeholder seed: treat as clean first night.
        if state.nValid == 0 {
            return seedState(value, cfg: cfg)
        }

        // Step 1: Winsorized EWMA update.
        // While young, widen the clamp band (inflate the effective spread) so an honest lower night
        // isn't clamped flat against a floor-tight band, and use the faster early center half-life so
        // the center tracks reality in days. Both relax to the normal values once settled.
        let effSpread = isYoung ? state.spread * earlySpreadInflate : state.spread
        let effLb = isYoung ? lambda(halfLife: earlyHalfLifeB) : lb
        let lo = state.baseline - winsorK * effSpread
        let hi = state.baseline + winsorK * effSpread
        let clamped = max(lo, min(hi, value))
        let newBaseline = effLb * clamped + (1.0 - effLb) * state.baseline

        let newN = state.nValid + 1
        let newSpread: Double
        var newSample: [Double] = []
        if hasColdStartPrior(cfg), usesColdStartSpread(state) {
            // COLD START: spread from the sample of nights so far, prior-shrunk (`coldStartSpread`). The
            // sample is dropped at the hand-over and the EWMA below continues from this estimate.
            // E8: the night enters the sample WINSORISED (the same clamp the centre just used), so one
            // artefact night cannot blow the young spread open while hard-outlier rejection is off.
            let sample = state.coldStartSample + [clamped]
            newSpread = coldStartSpread(sample, cfg: cfg) ?? cfg.floorSpread
            if newN < coldStartNights { newSample = sample }
        } else {
            // Spread uses the UNCLAMPED value so true deviations are tracked, measured against the OLD
            // centre: the deviation this night actually showed against the baseline it was judged by.
            // Measuring it after the centre had already moved toward the value shrank every deviation
            // by (1−λ), biasing the spread low (~5% settled, ~21% on the fast early half-life).
            let absDev = abs(value - state.baseline)
            newSpread = max(cfg.floorSpread, ls * absDev + (1.0 - ls) * state.spread)
        }

        return BaselineState(baseline: newBaseline, spread: newSpread, nValid: newN,
                             nightsSinceUpdate: 0,
                             status: computeStatus(nValid: newN, nightsSinceUpdate: 0),
                             coldStartSample: newSample)
    }

    /// Replay an ordered sequence of nightly values (oldest first) to build state.
    /// `nil` entries are treated as missing nights (skip-and-hold).
    public static func foldHistory(_ values: [Double?], cfg: MetricCfg,
                                   rejectHardOutliers: Bool = true) -> BaselineState {
        var state: BaselineState? = nil
        for v in values { state = update(state, value: v, cfg: cfg, rejectHardOutliers: rejectHardOutliers) }
        if let s = state { return s }
        let seed = (cfg.minVal + cfg.maxVal) / 2.0
        return BaselineState(baseline: seed, spread: cfg.floorSpread, nValid: 0,
                             nightsSinceUpdate: 0, status: .calibrating)
    }

    /// Fill the nights a baseline history is missing from another record of the SAME metric.
    ///
    /// A value already in `history` always wins; only an absent or empty night is filled. A night `nights`
    /// has no value for is skipped, never added as a missing one: a missing night ages the baseline.
    public static func backfill(_ history: inout [String: Double?],
                                with nights: [(day: String, value: Double?)]) {
        for night in nights {
            guard let value = night.value else { continue }
            if let existing = history[night.day], existing != nil { continue }
            history[night.day] = value
        }
    }

    /// Read the persisted manual-recalibration epoch (epoch SECONDS) for the HRV baseline.
    /// 0 = no recalibration. The Settings "Recalibrate HRV baseline" button writes now-seconds here.
    public static func hrvBaselineEpoch(_ defaults: UserDefaults = .standard) -> Double {
        defaults.double(forKey: hrvBaselineEpochKey)
    }

    /// Read the persisted manual-recalibration epoch (epoch SECONDS) for the wider RECOVERY baseline
    /// (resting HR / respiration / skin temp). 0 = no recalibration. Written alongside the HRV epoch by
    /// `recalibrateRecoveryBaselines`. A fold that wants to honour this passes it through the day-keyed
    /// `foldHistory(_:dayKeys:cfg:baselineEpoch:)` overload exactly like the HRV path.
    public static func recoveryBaselineEpoch(_ defaults: UserDefaults = .standard) -> Double {
        defaults.double(forKey: recoveryBaselineEpochKey)
    }

    /// Recalibrate every baseline that feeds Charge: drop the anchor so the ~4-night build-up restarts
    /// from `now`. This is the single source of truth behind the Settings "Recalibrate Charge baseline"
    /// button on all platforms — it writes `now` (epoch SECONDS) to BOTH the HRV epoch and the recovery
    /// epoch, so HRV (the dominant driver, already wired) and the resting-HR / respiration / skin-temp
    /// baselines re-anchor together. It does NOT delete any stored day: only the day from which the
    /// baselines re-learn moves. After this the next baseline computation re-seeds from the first
    /// on-or-after-`now` night, so Today honestly shows the calibrating/building state again.
    /// - Parameters:
    ///   - now: the anchor instant (epoch SECONDS). Defaults to the current time.
    ///   - defaults: the store to write to (overridable for tests).
    public static func recalibrateRecoveryBaselines(now: Double = Date().timeIntervalSince1970,
                                                    defaults: UserDefaults = .standard) {
        defaults.set(now, forKey: hrvBaselineEpochKey)
        defaults.set(now, forKey: recoveryBaselineEpochKey)
    }

    /// Replay an ordered sequence of nightly values (oldest first) to build state, honouring a
    /// manual recalibration `baselineEpoch` (epoch SECONDS; 0 = no recalibration).
    ///
    /// `dayKeys` runs parallel to `values` ("yyyy-MM-dd", same order/length). Any night whose day
    /// STARTS before `baselineEpoch` is ignored entirely (NOT a skip-and-hold — it is dropped, so the
    /// baseline re-seeds from the first on-or-after-epoch night). This lets the user reset a baseline
    /// that anchored too high: tap Recalibrate, and the Charge baseline re-learns from tonight onward.
    ///
    /// When `baselineEpoch <= 0` (the default / no recalibration) this is byte-identical to the plain
    /// `foldHistory(_:cfg:)`. When `baselineEpoch` is nil it is read from UserDefaults via
    /// `hrvBaselineEpoch()` so callers that already use the HRV config get recalibration for free.
    /// Diagnostic companion to the epoch-aware `foldHistory` (#731): how many nights that fold DROPS
    /// because they predate the recalibration epoch, plus the epoch itself as a `yyyy-MM-dd` day key
    /// (nil when no recalibration is set).
    ///
    /// Exists because a "Charge is stuck" report is otherwise unexplainable from a strap log. A user who
    /// taps "Recalibrate baseline" discards every earlier night and must re-earn `minNightsSeed` nights;
    /// tapping it again resets that progress to zero. A reporter did exactly that for two weeks — 15 valid
    /// HRV nights on file, but `nValid=3` and no Charge — and nothing in the log said the epoch was why.
    /// Mirrors the fold's drop rule EXACTLY (same UTC day-start parse, same strict `<` comparison), so the
    /// number reported is the number actually dropped.
    public static func epochDropDiagnostic(dayKeys: [String],
                                           baselineEpoch: Double? = nil) -> (dropped: Int, epochDay: String?) {
        let epoch = baselineEpoch ?? hrvBaselineEpoch()
        guard epoch > 0 else { return (0, nil) }
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd"
        let dropped = dayKeys.reduce(into: 0) { acc, key in
            if let d = fmt.date(from: key), d.timeIntervalSince1970 < epoch { acc += 1 }
        }
        return (dropped, fmt.string(from: Date(timeIntervalSince1970: epoch)))
    }

    public static func foldHistory(_ values: [Double?], dayKeys: [String], cfg: MetricCfg,
                                   baselineEpoch: Double? = nil) -> BaselineState {
        let epoch = baselineEpoch ?? hrvBaselineEpoch()
        guard epoch > 0 else { return foldHistory(values, cfg: cfg) }

        // Pre-build the day-start epoch (UTC) for each "yyyy-MM-dd" key once.
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd"

        var state: BaselineState? = nil
        for (i, v) in values.enumerated() {
            // Drop (not skip-and-hold) any night dated before the recalibration epoch.
            if i < dayKeys.count, let d = fmt.date(from: dayKeys[i]),
               d.timeIntervalSince1970 < epoch {
                continue
            }
            state = update(state, value: v, cfg: cfg)
        }
        if let s = state { return s }
        let seed = (cfg.minVal + cfg.maxVal) / 2.0
        return BaselineState(baseline: seed, spread: cfg.floorSpread, nValid: 0,
                             nightsSinceUpdate: 0, status: .calibrating)
    }

    /// POINT-IN-TIME baselines: for every day key in `asOf`, the state the epoch-aware
    /// `foldHistory(_:dayKeys:cfg:baselineEpoch:)` would return over ONLY the nights dated STRICTLY
    /// BEFORE that day. Day D is scored against the baseline as it stood after night D−1, and night D is
    /// folded in only afterwards.
    ///
    /// WHY this exists (F3): the Charge re-score folded the WHOLE history up to the newest night and then
    /// re-scored every day in the window against that one final state. So a day's Charge was measured
    /// against a baseline that already contained its own night (pulling every deviation toward zero) and
    /// every LATER night, which made a stored past score move each time a new night arrived. Scoring each
    /// day against its own prior state fixes both, and a past day's stored score is now stable: nothing
    /// dated on or after it can reach its baseline.
    ///
    /// Still ONE O(n + m log m) pass: the history is walked once in order and a snapshot is taken as the
    /// walk crosses each requested day. `dayKeys` must be ascending ("yyyy-MM-dd" sorts chronologically)
    /// and parallel to `values`; `asOf` may be in any order and may name days with no night of their own.
    /// A day with no earlier night gets the same empty calibrating seed `foldHistory` returns for an empty
    /// history. By construction `foldHistoryAsOf(v, k, asOf: [d])[d]` equals `foldHistory` over the
    /// prefix of `v` whose keys sort before `d` (pinned by `BaselinesAsOfTests`) — for every day ON OR
    /// AFTER the epoch.
    ///
    /// E8 — DAYS BEFORE THE EPOCH keep the baseline they had BEFORE the recalibration: the plain
    /// (epoch-free) fold of the nights before them. The epoch means "re-learn from here on"; it never
    /// meant "those earlier days had no baseline". Handing them the empty seed made their Charge nil on
    /// the next re-persist — a recalibration silently erased every earlier Charge. The same holds for a
    /// device-era cut passed as the epoch: a pre-era day folds only pre-era nights, i.e. its own era.
    public static func foldHistoryAsOf(_ values: [Double?], dayKeys: [String], cfg: MetricCfg,
                                       baselineEpoch: Double? = nil,
                                       asOf days: [String]) -> [String: BaselineState] {
        let epoch = baselineEpoch ?? hrvBaselineEpoch()
        // Same drop rule as the epoch-aware fold: UTC day-start parse, strict `<`. Built only when a
        // recalibration is actually set, so the no-epoch path does no date parsing at all.
        let fmt: DateFormatter? = {
            guard epoch > 0 else { return nil }
            let f = DateFormatter()
            f.calendar = Calendar(identifier: .gregorian)
            f.timeZone = TimeZone(secondsFromGMT: 0)
            f.dateFormat = "yyyy-MM-dd"
            return f
        }()
        let emptySeed = BaselineState(baseline: (cfg.minVal + cfg.maxVal) / 2.0, spread: cfg.floorSpread,
                                      nValid: 0, nightsSinceUpdate: 0, status: .calibrating)
        let n = min(values.count, dayKeys.count)
        var out: [String: BaselineState] = [:]
        var state: BaselineState? = nil
        // The epoch-free fold, kept only while a recalibration is set, for the days dated before it (E8).
        var preEpochState: BaselineState? = nil
        func beforeEpoch(_ key: String) -> Bool {
            guard let fmt, let d = fmt.date(from: key) else { return false }
            return d.timeIntervalSince1970 < epoch
        }
        var i = 0
        for day in Set(days).sorted() {
            while i < n && dayKeys[i] < day {
                if fmt != nil { preEpochState = update(preEpochState, value: values[i], cfg: cfg) }
                if !beforeEpoch(dayKeys[i]) { state = update(state, value: values[i], cfg: cfg) }
                i += 1
            }
            out[day] = beforeEpoch(day) ? (preEpochState ?? emptySeed) : (state ?? emptySeed)
        }
        return out
    }

    // MARK: - Device-era boundary (#459)

    /// The recalibration epoch (seconds, UTC start-of-day) at the LATEST device-era boundary in a
    /// source-tagged nightly history, for feeding `foldHistory`'s `baselineEpoch` so a baseline can't
    /// mix two brands' incompatible HRV scales (#459: an Oura→WHOOP switch has Oura RMSSD ~120–155 ms
    /// vs WHOOP ~72–112 ms with no overlap nights, so a straddling 30-night window reads the first
    /// WHOOP nights as "suppressed" against an Oura-inflated mean — a device artifact, not physiology).
    ///
    /// CONTRACT: `sourceDays` is exactly ONE `(dayKey "yyyy-MM-dd", sourceId)` per night — the day's
    /// WINNING source (the same per-day merge winner whose value the fold uses), NOT one row per source.
    /// The "current era" is read off the NEWEST day's brand, so an overlap day carrying two brands would,
    /// under the deterministic (day, sourceId) sort, let the lexically-later source (e.g. "oura-import" >
    /// "my-whoop") masquerade as the current brand. Passing one-per-day-winner makes that impossible; the
    /// same-day-tie handling below is only a determinism backstop, not a licence to pass raw multi-source
    /// rows. Any order is fine (it is sorted here).
    ///
    /// The epoch is the start of the first day of the LATEST contiguous single-brand era: walk
    /// newest→oldest while the brand matches the newest night's brand, and return that run's first day's
    /// start (a lone off-brand day inside the current era truncates it — fail-safe: it drops MORE history,
    /// never mixes scales). Returns 0.0 (no recalibration → `foldHistory` is byte-identical) when the
    /// whole history is ONE brand — so a single-device user, and a WHOOP user whose imported + computed +
    /// strap ids all bucket to "whoop", is completely unaffected.
    ///
    /// The brand bucket is intentionally coarse and NOT `DeviceFamily` (that only splits WHOOP 4 vs 5,
    /// both the same HRV scale): every WHOOP-origin id (the canonical import, the active strap, the
    /// "-noop" computed sibling, Health-Connect/Apple rows that ride the strap source) is ONE brand;
    /// each wearable-export brand (oura/fitbit/garmin) is its own. Pure + unit-pinned; the caller
    /// assembles `sourceDays` from the ORIGINAL per-source reads (brand is lost once a wearable day is
    /// re-homed under the computed WHOOP id, so detection must precede the merge). Mirrors the Kotlin twin.
    public static func deviceEraEpoch(_ sourceDays: [(day: String, sourceId: String)]) -> Double {
        if sourceDays.isEmpty { return 0.0 }
        // Total order by (day, sourceId) — a same-day mixed-brand row (an overlap night) must break the
        // tie IDENTICALLY to the Kotlin twin, so a plain by-day sort (Swift's is not stable) can't
        // diverge the computed epoch across platforms.
        let sorted = sourceDays.sorted { $0.day != $1.day ? $0.day < $1.day : $0.sourceId < $1.sourceId }
        let currentBrand = brandBucket(sorted.last!.sourceId)
        // No brand change anywhere → no epoch (byte-identical fold for every single-brand user).
        if !sorted.contains(where: { brandBucket($0.sourceId) != currentBrand }) { return 0.0 }
        // Walk back over the contiguous current-brand suffix; its first day opens the current era.
        var eraStartDay = sorted.last!.day
        for entry in sorted.reversed() {
            if brandBucket(entry.sourceId) != currentBrand { break }
            eraStartDay = entry.day
        }
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.date(from: eraStartDay)?.timeIntervalSince1970 ?? 0.0
    }

    /// Coarse HRV-scale brand for a source id (#459). Every WHOOP-origin id shares ONE scale; each
    /// wearable-export brand is its own. Unknown ids bucket to "whoop" (the strap source and its Apple/
    /// Health-Connect riders), so only a positively-identified wearable export changes the era. Mirrors
    /// the Kotlin twin.
    static func brandBucket(_ sourceId: String) -> String {
        // `hasPrefix` deliberately catches BOTH the export id ("oura-import") and the cloud id
        // ("oura-api"), so an Oura-cloud era and an Oura-export era read as the same brand.
        if sourceId.hasPrefix("oura") { return "oura" }
        if sourceId.hasPrefix("fitbit") { return "fitbit" }
        if sourceId.hasPrefix("garmin") { return "garmin" }
        // "apple-health" / "health-connect" fall through to "whoop" ON PURPOSE: NOOP's Apple/HC daily
        // rows ride the strap source's scale, and HC is a pass-through whose true origin is unknowable,
        // so they must NOT open a false era boundary against WHOOP nights.
        return "whoop"
    }

    // MARK: - Deviation

    /// Convert a state's EWMA-abs-dev spread to an approximate Gaussian σ: 1.253 × spread,
    /// floored so a caller never divides by ~0. 1.253 is E[|X−μ|] = σ·√(2/π) inverted
    /// (E[|X−μ|] ≈ σ/1.253 for a Gaussian). Shared by `deviation()` below and by any other
    /// z-scoring caller (e.g. `DaytimeStress`'s baseline-relative mode) so the conversion has
    /// exactly one definition.
    public static func sigma(_ state: BaselineState) -> Double {
        max(1.253 * state.spread, 1e-9)
    }

    /// Compute z / delta / ratio / in-normal-range for a value vs a baseline.
    /// z uses (value − baseline) / sigma(state); see `sigma(_:)` for the 1.253 conversion.
    public static func deviation(_ value: Double, state: BaselineState) -> Deviation {
        let sig = sigma(state)
        let z = (value - state.baseline) / sig
        let delta = value - state.baseline
        let ratio = state.baseline != 0 ? (value / state.baseline - 1.0) : 0.0
        return Deviation(z: z, delta: delta, ratio: ratio, inNormalRange: abs(z) <= 1.0)
    }

    // MARK: - Trailing-window mean/SD (simple, auditable)

    /// Rolling personal baseline from the trailing `window` valid nights, as a
    /// plain mean and sample SD (ddof=1). This is the task's "trailing 30-day
    /// mean/SD" path: no recency weighting, maximally explainable.
    ///
    /// Physiologically implausible values (outside cfg bounds) and nils are
    /// dropped. The spread returned is stored in the SAME internal units the
    /// Winsor EWMA uses (abs-dev space), i.e. SD / 1.253, so that
    /// `deviation()` recovers the intended Gaussian σ unchanged.
    ///
    /// - Parameters:
    ///   - values: ordered nightly values (oldest → newest); nils allowed.
    ///   - cfg: metric config (bounds + floor spread).
    ///   - window: number of trailing valid nights to use (default 30).
    public static func rollingMeanSD(_ values: [Double?], cfg: MetricCfg, window: Int = 30) -> BaselineState {
        let valid = values.compactMap { v -> Double? in
            guard let v = v, cfg.minVal <= v && v <= cfg.maxVal else { return nil }
            return v
        }
        guard !valid.isEmpty else {
            let seed = (cfg.minVal + cfg.maxVal) / 2.0
            return BaselineState(baseline: seed, spread: cfg.floorSpread, nValid: 0,
                                 nightsSinceUpdate: 0, status: .calibrating)
        }
        let trailing = valid.suffix(window)
        let n = trailing.count
        let mean = trailing.reduce(0, +) / Double(n)

        let sd: Double
        if n >= 2 {
            var ss = 0.0
            for v in trailing { let d = v - mean; ss += d * d }
            sd = (ss / Double(n - 1)).squareRoot()
        } else {
            // Single sample: no dispersion estimate; fall back to the σ floor.
            sd = cfg.floorSpread * 1.253
        }

        // Apply the σ floor in σ-space, then convert to internal abs-dev space.
        let sigmaFloored = max(cfg.floorSpread, sd)
        let spreadInternal = sigmaFloored / 1.253

        return BaselineState(baseline: mean, spread: spreadInternal, nValid: n,
                             nightsSinceUpdate: 0,
                             status: computeStatus(nValid: n, nightsSinceUpdate: 0))
    }
}

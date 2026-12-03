import Foundation

// LevelBaselines.swift — the baselines, and why they are frozen.
//
// iOS lane. This scale no longer matches the Android `LevelBaselines`: the level was rebuilt on iOS to
// have no ceiling (see `LevelEngine`), and the Android lane was deliberately left as it is.
//
// Each metric's centre, spread and useful range, derived from the wearer's own history and then never
// touched again.
//
// THIS IS THE WHOLE POINT. A rolling baseline makes you run to stand still: improve, and your own mean
// rises with you, your score falls back toward the middle, and the level hands the gain straight back.
// Frozen, a level is a fixed yardstick — the number moves only when the body does. And with no ceiling
// on the scale, a body that outgrows its old range keeps scoring above 100 rather than pressing against
// a cap.
//
// THE RANGE IS THE 5th AND 95th PERCENTILE, not the literal smallest and largest samples. The top of the
// range is what a score of 100 MEANS — "your own 95th-percentile day" — and one corrupt reading at
// freeze time would otherwise define 100 for good, somewhere the wearer can never reach again.

/// One metric's frozen reference.
///
/// `mean` is where a score of 50 sits. `max` (the 95th percentile) is 100 for a metric where higher is
/// better; `min` (the 5th) is 100 where lower is better. Nothing is clipped: a reading beyond the range
/// scores beyond 100, and one far below the mean scores below 0.
public struct Baseline: Equatable, Sendable {
    public let mean: Double
    public let sd: Double
    public let min: Double
    public let max: Double

    public init(mean: Double, sd: Double, min: Double, max: Double) {
        self.mean = mean
        self.sd = sd
        self.min = min
        self.max = max
    }

    /// Guards a degenerate spread.
    ///
    /// SCALE-RELATIVE, NOT A LITERAL 1.0 — the same fix, for the same reason, as `MuscleBaseline.safeSd`.
    /// These metrics do not share a unit: `strengthIndex` lives around 1.0 and `chronicLoad` around
    /// 3,000. A hard-coded SD of 1 made the fallback span 1.645 on both, so a DOUBLED one-rep max scored
    /// 80 and could never reach 100, while a chronic load ten kilograms above the mean scored 354 — and
    /// `score` is documented unbounded, so nothing clipped it. Half the mean says "half a typical reading
    /// is one SD", which is coarse but true to whatever scale the metric is on.
    ///
    /// Reached through `score`'s degenerate-span branch, which fires whenever `max == mean` — normal for
    /// a metric that barely moved over the freeze window, and the ordinary case for a flat
    /// `strengthIndex`.
    public var safeSd: Double {
        if sd > 1e-6 { return sd }
        let magnitude = Swift.abs(mean)
        if magnitude > 1e-6 { return magnitude * 0.5 }
        return 1
    }

    /// The score of `value`: 50 at the mean, 100 at the wearer's 95th-percentile day in the good
    /// direction, linear either side, and UNBOUNDED both ways.
    ///
    /// When the good end of the range sits on the mean — a metric that barely moved at freeze time —
    /// the distance is taken as 1.645 SD instead, which is where the 95th percentile of a normal spread
    /// would be, so the scale still has a sensible slope.
    public func score(_ value: Double, higherIsBetter: Bool) -> Double {
        let best = higherIsBetter ? max : min
        var span = best - mean
        if abs(span) < 1e-6 { span = (higherIsBetter ? 1 : -1) * 1.645 * safeSd }
        return 50 + 50 * (value - mean) / span
    }
}

/// Which metrics the level reads. Named so a missing one can be reported by name.
///
/// Every metric that is a 7-day mean in the level is baselined AS a 7-day mean: a rolling mean swings far
/// less than single days, and a 95th percentile taken from single days would put 100 somewhere a weekly
/// average can never reach.
public enum LevelMetric: String, CaseIterable, Sendable, Codable {
    /// Deep + REM minutes a night (7-night mean).
    case restorativeMin
    /// How far bedtime and wake time moved against the night before, in minutes (7-night mean, lower is
    /// better). Epoch 4 briefly redefined it as a 14-night wake SD; epoch 5 restored this definition.
    case sleepRegularityMin
    /// Sleep length: the 7-night mean of asleep ÷ the fixed reference (epoch 6). Higher is better, and
    /// NOT capped — see `LevelEngine`'s header.
    case sleepDurationRatio
    case hrv
    case rhr
    case vo2max
    case respRate
    /// Estimated-1RM strength index (see `StrengthIndex`): 1.0 is typical for the exercises trained.
    case strengthIndex
    /// Chronic training load: a 42-day exponentially weighted volume load.
    case chronicLoad
    /// Chronic cardio load: the 42-day exponentially weighted average of cardio minutes × zone.
    case cardioLoad
    /// Mean RMSSD over the day's still, scored waking hours — daytime calm (7-day mean).
    case daytimeRmssd
}

public enum LevelBaselines {

    /// How many readings a metric needs before its own history is used instead of the table.
    ///
    /// SIX WEEKS, AND THE OVERLAP IS WHY. Every reading here is a 7-day rolling mean, one per calendar
    /// day (`LevelWiring.baselineHistory`), so consecutive readings share six of their seven days: a run
    /// of `n` of them is worth roughly `n / 7` INDEPENDENT weeks, not `n` independent samples. At the old
    /// 14 that was two independent weeks, and the 5th/95th percentiles taken from it — the two numbers
    /// that define what 0 and 100 MEAN for this wearer — were estimated from a fortnight and then frozen
    /// for good. 42 gives six independent weeks, which is the least that makes a percentile of a rolling
    /// mean worth freezing.
    ///
    /// A metric below this is scored against `table` and NOT written down (see `LevelBaselineStore`), so
    /// raising the bar delays freezing rather than freezing something worse.
    public static let minSamples = 42

    public static let rangeLowPct: Double = 5
    public static let rangeHighPct: Double = 95

    /// The fallback table, for a metric with too little history YET. Never frozen — see
    /// `LevelBaselineStore`: a metric on the table is re-derived on every load until its own history
    /// is deep enough, and frozen then.
    public static let table: [LevelMetric: Baseline] = [
        .restorativeMin: entry(mean: 170, sd: 25),
        .sleepRegularityMin: entry(mean: 45, sd: 15),
        // A week at 95 % of the reference length, ± 8 %.
        .sleepDurationRatio: entry(mean: 0.95, sd: 0.08),
        .hrv: entry(mean: 50, sd: 8),
        .rhr: entry(mean: 60, sd: 5),
        .vo2max: entry(mean: 45, sd: 5),
        .respRate: entry(mean: 16, sd: 1.5),
        .strengthIndex: entry(mean: 1.0, sd: 0.08),
        .chronicLoad: entry(mean: 3000, sd: 1200),
        .cardioLoad: entry(mean: 35, sd: 18),
        .daytimeRmssd: entry(mean: 35, sd: 7),
    ]

    private static func entry(mean: Double, sd: Double) -> Baseline {
        Baseline(mean: mean, sd: sd, min: mean - 1.645 * sd, max: mean + 1.645 * sd)
    }

    /// Whether `history` is deep enough to freeze this metric.
    public static func isDerivable(_ history: [Double]) -> Bool {
        history.filter(\.isFinite).count >= minSamples
    }

    /// Derive one metric's baseline, or its table entry when the history is too thin.
    ///
    /// The SD is the POPULATION form (divide by n).
    public static func derive(_ metric: LevelMetric, history: [Double]) -> Baseline {
        let xs = history.filter { $0.isFinite }.sorted()
        guard xs.count >= minSamples else { return table[metric] ?? entry(mean: 50, sd: 15) }
        let mean = xs.reduce(0, +) / Double(xs.count)
        let variance = xs.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(xs.count)
        return Baseline(
            mean: mean,
            sd: variance.squareRoot(),
            min: percentile(xs, rangeLowPct),
            max: percentile(xs, rangeHighPct)
        )
    }

    public static func deriveAll(history: [LevelMetric: [Double]]) -> [LevelMetric: Baseline] {
        var out: [LevelMetric: Baseline] = [:]
        for metric in LevelMetric.allCases {
            out[metric] = derive(metric, history: history[metric] ?? [])
        }
        return out
    }

    /// Linear-interpolated percentile over an ALREADY SORTED array.
    public static func percentile(_ sorted: [Double], _ pct: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        guard sorted.count > 1 else { return sorted[0] }
        let rank = (pct / 100) * Double(sorted.count - 1)
        let lo = Int(rank)
        let hi = Swift.min(lo + 1, sorted.count - 1)
        let frac = rank - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }
}

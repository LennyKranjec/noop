import Foundation

// LevelDrivers.swift — naming the lever.
//
// iOS lane; the Android twin is unchanged and names different metrics.
//
// The header says which PART has the most room. The lever names the METRIC inside it — "rhr" under the
// heart, "regularity" under the moon — because a glyph alone leaves the wearer to guess what to do.
//
// PICKED BY THE SAME RULE THE PARTS ARE: the sub-metric with the most room to the wearer's own 100,
// after its share of the part. When every sub-metric is already at or past 100 the lowest-scoring one is
// named, because that is still where the next point is cheapest.

/// The named metric behind a part's score, as the header's lever labels it.
///
/// `sleepHrv` and `meditation` are no longer produced (epoch 6: HRV is counted once, in heart; meditation
/// only deducts). They stay so a stored driver still decodes.
public enum LevelDriver: String, CaseIterable, Sendable, Codable {
    case restorativeSleep
    case sleepHrv
    case sleepRegularity
    /// Sleep length.
    case sleepDuration
    case hrv
    case rhr
    case vo2max
    case respRate
    case strength
    case trainingLoad
    /// Cardio minutes × heart-rate zone.
    case cardio
    case daytimeCalm
    case meditation

    public var part: LevelPart {
        switch self {
        case .restorativeSleep, .sleepHrv, .sleepRegularity, .sleepDuration: return .sleep
        case .hrv, .rhr: return .heart
        case .vo2max, .respRate, .cardio: return .lungs
        case .strength, .trainingLoad: return .muscle
        case .daytimeCalm, .meditation: return .focus
        }
    }
}

/// One metric and the level points between it and the wearer's own 100.
public struct MetricLever: Equatable, Sendable, Codable {
    public let part: LevelPart
    /// Nil when only the part is known.
    public let driver: LevelDriver?
    public let headroom: Double

    public init(part: LevelPart, driver: LevelDriver?, headroom: Double) {
        self.part = part
        self.driver = driver
        self.headroom = headroom
    }
}

public enum LevelDrivers {

    /// Every measured metric with room left, the biggest first.
    ///
    /// RANKED METRIC BY METRIC ACROSS THE PARTS. Ranking the parts first and naming one metric inside each
    /// put heart and sleep on top almost every day, because those two carry the most weight, whatever the
    /// single readings did. The points are the level's own: the metric's share of its part (re-shared over
    /// the metrics that were measured) × the part's effective weight × the distance to 100.
    public static func metricLevers(
        inputs: LevelInputs,
        baselines: [LevelMetric: Baseline]
    ) -> [MetricLever] {
        guard let breakdown = LevelEngine.compute(inputs: inputs, baselines: baselines) else { return [] }
        var out: [MetricLever] = []
        for component in breakdown.components where component.effectiveWeight > 0 {
            let present = subScores(component.part, inputs, baselines).filter { $0.1 != nil && $0.2 > 0 }
            let total = present.reduce(0.0) { $0 + $1.2 }
            guard total > 0 else { continue }
            for (driver, score, share) in present {
                guard let score, score.isFinite, score < 100 else { continue }
                out.append(MetricLever(part: component.part, driver: driver,
                                       headroom: (100 - score) * share / total * component.effectiveWeight))
            }
        }
        // Stable on ties, so equal metrics do not swap places between two loads.
        return out.enumerated()
            .sorted { a, b in
                a.element.headroom == b.element.headroom
                    ? a.offset < b.offset : a.element.headroom > b.element.headroom
            }
            .map(\.element)
    }

    private static func subScores(_ part: LevelPart, _ inputs: LevelInputs,
                                  _ baselines: [LevelMetric: Baseline]) -> [(LevelDriver, Double?, Double)] {
        switch part {
        case .sleep: return LevelEngine.sleepSubScores(inputs, baselines)
        case .heart: return LevelEngine.heartSubScores(inputs, baselines)
        case .lungs: return LevelEngine.lungsSubScores(inputs, baselines)
        case .muscle: return LevelEngine.muscleSubScores(inputs, baselines)
        case .focus: return LevelEngine.focusSubScores(inputs, baselines)
        }
    }

    /// Which metric inside `part` has the most room, or nil when nothing measured it.
    public static func driver(
        for part: LevelPart,
        inputs: LevelInputs,
        baselines: [LevelMetric: Baseline]
    ) -> LevelDriver? {
        let subs = subScores(part, inputs, baselines)
        let present = subs.compactMap { s in s.1.map { (driver: s.0, score: $0, share: s.2) } }
        guard !present.isEmpty else { return nil }
        let withRoom = present.map { ($0.driver, Swift.max(0, 100 - $0.score) * $0.share, $0.score) }
        if let best = withRoom.filter({ $0.1 > 0 }).max(by: { $0.1 < $1.1 }) { return best.0 }
        return withRoom.min(by: { $0.2 < $1.2 })?.0
    }
}

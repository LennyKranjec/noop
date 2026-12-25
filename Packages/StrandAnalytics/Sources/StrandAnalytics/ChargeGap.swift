import Foundation

/// Why a day has no Charge of its own, and what brings it back.
///
/// `RecoveryScorer` refuses a night for one of a few reasons and answers all of them with nil, so every
/// screen showed the same bare dash. This names the FIRST thing that is missing, in the order the scorer
/// needs them: the night, its HRV, its resting heart rate, then the baseline the HRV is judged against. It
/// never supplies a stand-in value.
///
/// The Level can exist on such a day: it is settled from the last seven nights and is written after its
/// deadline with whatever is there, while Charge needs THIS night's own HRV.
public enum ChargeGap: Equatable, Sendable {
    /// No night on record for the day yet.
    case noNight
    /// Beats were recorded, but the night banked more beat-time than it lasted (the same beats stored more
    /// than once), so the HRV was withheld (#1118).
    case hrvWithheld
    /// The night has no HRV at all.
    case noHRV
    /// The night has no resting heart rate.
    case noRestingHR
    /// Too few nights with HRV before this one.
    case baselineForming(nights: Int, needed: Int)
    /// More than `Baselines.staleDays` nights in a row without HRV. One night with HRV restarts it, so the
    /// Charge is back the night AFTER that one.
    case baselineStale
    /// Everything the score needs is there, but no score has been written.
    case notScoredYet

    /// - Parameters:
    ///   - hasNight: the day carries a recorded sleep.
    ///   - beatsOverCounted: the night's `hrv_rr_overcount` flag.
    ///   - hrvBaseline: the baseline folded from the nights BEFORE this day, as the score reads it.
    public static func resolve(hasNight: Bool, avgHrv: Double?, restingHr: Int?,
                               beatsOverCounted: Bool, hrvBaseline: BaselineState) -> ChargeGap {
        guard hasNight || avgHrv != nil else { return .noNight }
        guard avgHrv != nil else { return beatsOverCounted ? .hrvWithheld : .noHRV }
        guard restingHr != nil else { return .noRestingHR }
        switch hrvBaseline.status {
        case .stale:
            return .baselineStale
        case .calibrating:
            return .baselineForming(nights: min(hrvBaseline.nValid, Baselines.minNightsSeed),
                                    needed: Baselines.minNightsSeed)
        case .provisional, .trusted:
            return .notScoredYet
        }
    }
}

import Foundation
import StrandAnalytics
import WhoopStore

// ChargeGapReader.swift — "why is there no Charge today?", read from the same rows the Charge screen shows.

/// `DailyMetric` is not declared Sendable; the array is read-only once boxed.
private struct ChargeGapDays: @unchecked Sendable {
    let days: [DailyMetric]
}

@MainActor
enum ChargeGapReader {
    /// The first thing `dayKey`'s Charge is missing. Only worth calling when the day shows no Charge.
    static func read(dayKey: String, repo: Repository) async -> ChargeGap {
        let box = ChargeGapDays(days: await repo.chargeHistoryDays())
        let flags = await repo.exploreSeries(key: "hrv_rr_overcount", source: "my-whoop", days: 14)
        let overCounted = (flags.last { $0.day == dayKey }?.value ?? 0) > 0
        return await runUnescalated(priority: .userInitiated) {
            let row = box.days.last { $0.day == dayKey }
            // Only nights BEFORE this day, exactly as the score's own baseline.
            let history = box.days.filter { $0.day < dayKey }.sorted { $0.day < $1.day }
            let values = history.map(\.avgHrv)
            let baseline = Baselines.foldHistoryAsOf(values, dayKeys: history.map(\.day), cfg: Baselines.hrvCfg,
                                                     asOf: [dayKey])[dayKey]
                ?? Baselines.foldHistory(values, cfg: Baselines.hrvCfg)
            return ChargeGap.resolve(hasNight: (row?.totalSleepMin ?? 0) > 0, avgHrv: row?.avgHrv,
                                     restingHr: row?.restingHr, beatsOverCounted: overCounted,
                                     hrvBaseline: baseline)
        }
    }
}

extension ChargeGap {
    /// What is missing and when the value comes, in one or two plain sentences.
    var text: String {
        switch self {
        case .noNight:
            // The night was evaluated and nothing was found: say so, with what there was to look at.
            if let evidence = NightEvidence.load(day: Repository.localDayKey(Date())) {
                return String(localized: "No Charge: no sleep was recognised last night.") + " " + evidence.text
            }
            return String(localized: "No Charge yet: last night is not recorded yet. It comes once the strap has synced and the night is evaluated.")
        case .hrvWithheld:
            return String(localized: "No Charge: last night's heartbeats were stored twice, so its HRV is not reliable. It comes back after the next night recorded cleanly.")
        case .noHRV:
            return String(localized: "No Charge: no HRV was measured last night. It comes back after the next night with HRV.")
        case .noRestingHR:
            return String(localized: "No Charge: last night has no resting heart rate. It comes back after the next night with one.")
        case .baselineForming(let nights, let needed):
            return String(localized: "No Charge yet: \(nights) of \(needed) nights with HRV are there to compare with. It starts once all \(needed) are.")
        case .baselineStale:
            return String(localized: "No Charge: HRV was missing for more than \(Baselines.staleDays) nights in a row. After one night with HRV it is back the night after.")
        case .notScoredYet:
            return String(localized: "Last night is complete, but its Charge is not calculated yet. It comes with the next evaluation.")
        }
    }
}

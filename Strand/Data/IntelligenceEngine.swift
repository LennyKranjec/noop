import Dispatch
import Foundation
import Combine
import WhoopProtocol
import WhoopStore
import StrandAnalytics

/// On-device "intelligence": computes recovery / day-strain / sleep from the raw strap streams using
/// the same model shape WHOOP uses (HRV vs personal baseline ~60%, resting HR ~20%, sleep ~15%,
/// respiration ~5%; strain 0–21 from cardiovascular load). This is what makes NOOP independent of
/// WHOOP's cloud , for any day the strap collected raw data with NOOP connected, NOOP scores it
/// itself rather than relying on the values WHOOP computed in the imported CSV.
@MainActor
final class IntelligenceEngine: ObservableObject {
    /// Minimum raw HR samples a day needs before it is scored at all. Mirrors the Kotlin
    /// `IntelligenceEngine.MIN_HR_SAMPLES`, which has been a named constant there while this side carried
    /// the literal in more than one place — so a threshold change had to find every copy on this platform
    /// and exactly one on the other.
    /// Spelled `IntelligenceEngine.minHrSamples` at both use sites rather than `Self.` — both are inside
    /// the `Task.detached` @Sendable closure, and the explicit type name cannot raise a dynamic-`Self` or
    /// closure-capture question there. No app-target Swift compiles outside app-build, so the boring form
    /// is worth the few characters.
    static let minHrSamples = 200

    private let dayCycleCache = DayCycleIntelligenceIntegration.Cache()
    private let repo: Repository
    private let profile: ProfileStore
    /// The CANONICAL id under whose `-noop` sibling this engine WRITES the computed daily rows, and from
    /// which it reads the imported-only baseline (`hist`). STABLE on "my-whoop", it must NOT follow the
    /// active strap, or a remove+re-add would orphan the computed history banked under the canonical id
    /// (the #814 follow-up union model). The engine still reads + scores a re-added strap's RAW streams:
    /// per-day owner resolution (`resolveDayOwner`) reads the registry's OWN active id directly (`regActiveId`
    /// below) and pulls each day's raw under the resolved owner, then persists the result to this STABLE
    /// canonical `-noop` sibling. The Repository's union read then surfaces both the canonical computed
    /// history and the active strap's live data together. So this never moves after construction.
    private let deviceId: String

    @Published var results: [Computed] = []      // newest first
    @Published var computing = false
    @Published var note: String?

    /// #899-A re-arm: a `force: true` recompute (a post-backfill rescore AppModel kicks off after a sync)
    /// that arrives while an idle-tick pass already holds the `computing` lock would otherwise be SILENTLY
    /// dropped, so a freshly-synced night intermittently never gets re-scored until the next cycle and Today
    /// falls back to the last scored day. Instead the dropped force sets this flag; the in-flight pass's
    /// `defer` re-invokes `analyzeRecent(force: true)` ONCE when it clears. A single re-arm (the flag is
    /// cleared BEFORE the re-invoke) bounds it to one extra pass , no recompute storm.
    private var pendingForcedRescore = false
    /// #899 heal bound: true while the last heal already re-armed a rescore, so a heal firing again on
    /// the very next pass cannot re-arm a second time (the Android twin is hard-bounded to exactly one
    /// re-pass; this mirrors it). Reset by any pass whose heal finds nothing, restoring the budget.
    private var healRearmedThisCycle = false
    /// A pass is running whose first step already scored and saved last night (see `recentFirstDays`): what is
    /// left of it re-scores the days before. Whoever waits for LAST NIGHT need not wait for that.
    private(set) var onlyOlderDaysLeft = false
    /// The last nights are in, but the days before them were never scored by this version: the Level, which
    /// also reads those and is written once, waits for the full pass. Cleared by the next one.
    private(set) var fullPassOwed = false
    /// The fingerprint the last nights were last scored against.
    private var lastNightsKey: String?

    /// THE LAST NIGHTS FIRST. A pass scores its 21 days in one go and saves at the very end. After a launch it
    /// has nothing to reuse, so it can take minutes, and an app closed before the end had saved nothing: the
    /// next launch started over, and last night never appeared. So a cold pass, and the launch itself, score
    /// these newest days on their own first and save them.
    nonisolated static let recentFirstDays = 2

    /// A NIGHT CORRECTED, DELETED OR ADDED BY HAND REACHES EVERY FIGURE NOW. `analyzeRecent()` returned at once
    /// while another pass was running, and the correction was only picked up whenever that one had finished and
    /// run again. This waits for its turn, scores from that night up to today, has the level look again, and
    /// then lets the normal pass follow.
    func rescoreAfterSleepEdit(endTs: Int) async {
        guard await repo.storeHandle() != nil else { return }
        let calendar = Calendar.current
        let back = calendar.dateComponents([.day],
                                           from: calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(endTs))),
                                           to: calendar.startOfDay(for: Date())).day ?? 0
        let width = min(max(back + 1, Self.recentFirstDays), 60)
        // A pass takes minutes at most; the limit only keeps a stuck one from holding this forever.
        for _ in 0..<1_800 {
            if !computing, await analyzeRecent(maxDays: width, force: true, recentOnly: true) { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        await repo.refresh()
        await LevelBarModel.shared.reload(repo: repo)
        await analyzeRecent()
    }

    /// Score and save only last night and the day before it. False when nothing changed since the last full
    /// pass, or another pass is running (it does the same first).
    @discardableResult
    func scoreLastNights() async -> Bool {
        let ran = await analyzeRecent(maxDays: Self.recentFirstDays, force: true, skipIfUnchanged: true,
                                      recentOnly: true)
        // A request that arrived meanwhile asked for a full pass.
        if pendingForcedRescore, !computing {
            pendingForcedRescore = false
            if RescoreBackgroundScheduler.isBackgrounded {
                // A full pass started here would be cut off; the owed mark has it run on the next opening.
                RescoreBackgroundScheduler.markRescoreOwed()
            } else {
                Task { await self.analyzeRecent(force: true) }
            }
        }
        return ran
    }

    /// #1005 BATTERY: in-memory per-day reuse for `analyzeRecent`'s pass-1 loop, keyed by day → (per-day
    /// cache key, the scored `DayScan`). On a heavy user (21 nights, ~178 k HR rows/night, a 1.26 GB store)
    /// every `newData` re-score re-read *every* night's raw streams and re-ran `analyzeDay`, even though a
    /// post-offload only ever adds rows to the 1–2 most-recent days — median ~4.6 min / pass, all CPU, fired
    /// back-to-back through an offload storm. Pass 1 already keeps only each night's small result (NOT the
    /// raw streams) and every field except recovery is baseline-independent, so a night whose scored inputs
    /// are unchanged since it was last scored re-produces a byte-identical `DayScan`: reuse it and skip the 7
    /// stream reads + `analyzeDay`. FAIL-SAFE — a miss, any un-cacheable owner, any active Test-Centre
    /// trace, or a config change all fall through to the identical full path; the cache only ever skips the
    /// analyzeDay STAGE, so pass 2 (baselines, recovery recompute, stale-day eviction, heal) is byte-
    /// unaffected and there is no banking / data-loss surface. In-memory + per-device; never persisted,
    /// never crosses `.noopbak`. The engine is a single long-lived instance (AppModel), so this survives the
    /// storm's back-to-back passes the drain is made of. See `AnalyzeRecentDayCache` (StrandAnalytics).
    private var dayScanCache: [String: (key: String, scan: DayScan)] = [:]
    /// UserDefaults key holding the persisted `stepsMotionCache` payload. Versioned in the key as well as
    /// in the payload header so a format change cannot even be read, let alone half-parsed.
    private static let stepsMotionCacheDefaultsKey = "analyzeRecent.stepsMotionCache.v1"
    /// Whether this process has already seeded `stepsMotionCache` from `stepsMotionCacheDefaultsKey`. The
    /// read happens once per process, not once per pass: after the first pass the in-memory cache is at
    /// least as fresh as the payload, so re-reading it could only ever put back what we just pruned.
    private var stepsMotionCacheLoaded = false
    /// The payload currently in UserDefaults, so an unchanged cache does not rewrite it. A pass that reused
    /// every day renders the string it read, and the passes that do so are the back-to-back ones an offload
    /// storm is made of — writing ~4 KB on each of them to store what is already there is the cost this
    /// avoids. Not an assumption about what the store does with an identical value: it simply is not asked.
    private var stepsMotionCachePersisted = ""
    /// Per-day steps-calibration motion folds, `[day: (key, motion)]`, keyed by `StepsMotionCache.cacheKey`.
    /// In-memory and per-process exactly like `dayScanCache`; see `StepsMotionCache` for why this one needs
    /// no config signature. Pruned to the calibration window each pass so it cannot grow without bound.
    private var stepsMotionCache: [String: (key: String, motion: Double)] = [:]
    /// The scoring-config signature the `dayScanCache` entries were produced under (profile / baselines1 /
    /// tz / sleep need+consistency / habitual midsleep / stager toggles). Those feed `analyzeDay` but are
    /// pass-global, not in the per-day key, so when the current pass's signature differs every cached scan is
    /// potentially stale and the whole cache is dropped. Empty until the first pass.
    private var dayScanCacheConfigSig = ""

    /// Names of the config-signature fields, in the exact order `dayCacheConfigSig` builds them.
    ///
    /// Kept beside the reader rather than at the construction site so that site stays a plain value list.
    /// The cost is that the two must stay in step, which `changedConfigField` refuses to guess about when
    /// they are not. Kotlin twin: `IntelligenceEngine.DAY_CACHE_CONFIG_FIELDS`.
    ///
    /// `nonisolated` for the same reason the reader below is: the engine is @MainActor, so a plain
    /// `static let` inherits that isolation, and neither a nonisolated function nor a synchronous test
    /// could then touch it. `[String]` is Sendable, so sharing it is safe.
    nonisolated static let dayCacheConfigFields: [String] = [
        "hrvBaseline", "rhrBaseline", "age", "sex", "stepTicksPerStep", "maxHROverride",
        "tzOffset", "sleepNeedHours", "sleepConsistency", "habitualMidsleep",
        "experimentalSleepV2", "motionAwareWake", "deepHrvWindow", "spo2CandidateDisplay",
        "effortMethod", "dayCycleMode",
    ]

    /// Which config field(s) moved between two signatures, for the `configDropped` tally.
    ///
    /// `configDropped` said a 21-day re-score happened because the pass-global config changed, and stopped
    /// there. A field log pointed at a rolling BASELINE as the likeliest mover, but naming it from the
    /// outside is a guess; this names it from the data.
    ///
    /// Never guesses: "first" on the first drop of a process, because the signature starts EMPTY rather
    /// than nil and there is nothing to diff against, and "unknown" when the two signatures do not have
    /// the field count this list describes, because a mislabelled field sends a reader somewhere the data
    /// never pointed.
    ///
    /// `nonisolated` because it is a pure function of its arguments: the engine is @MainActor, and without
    /// this the rule would inherit that isolation and could not be driven from a synchronous test.
    /// Kotlin twin: `IntelligenceEngine.changedConfigField`.
    nonisolated static func changedConfigField(previous: String, current: String) -> String {
        if previous.isEmpty { return "first" }
        let a = previous.split(separator: "|", omittingEmptySubsequences: false)
        let b = current.split(separator: "|", omittingEmptySubsequences: false)
        guard a.count == b.count, b.count == dayCacheConfigFields.count else { return "unknown" }
        let moved = b.indices.filter { a[$0] != b[$0] }.map { dayCacheConfigFields[$0] }
        return moved.isEmpty ? "none" : moved.joined(separator: "+")
    }

    /// Who supplies the dashboard headline for a By-Day row. The By-Day card always shows NOOP's OWN
    /// on-device numbers, but the WHOLE-DASHBOARD value for the same day can come from an IMPORTED row
    /// that won the per-day merge (imports win field-by-field over computed , see Repository.mergeDaily).
    /// We resolve the REAL provenance so the card's badge tells a strap-scored night apart from an
    /// imported one, instead of always claiming "NOOP-computed". (Sleep overhaul §2.6 honesty fix.)
    /// The `stages=` token of the per-day sleep diagnostic line (#386): `<deep>+<rem>+<light>=<sum>` in
    /// rounded minutes when the day carries a full banked stage split, `nil` when any component is
    /// absent (an unstaged night, or an imported day that only brought a total). The sum is printed
    /// rather than left to the reader so a rollup-vs-stages divergence — the exact identity a "homepage
    /// disagrees with the Sleep tab" report hinges on — is a one-line visual check against the
    /// `totalSleepMin=` field beside it. Pure; mirrors the Android `sleepStagesLogToken` byte-for-byte.
    static func sleepStagesLogToken(deep: Double?, rem: Double?, light: Double?) -> String {
        guard let deep, let rem, let light else { return "nil" }
        return "\(Int(deep.rounded()))+\(Int(rem.rounded()))+\(Int(light.rounded()))=\(Int((deep + rem + light).rounded()))"
    }

    enum DaySource: Equatable {
        /// NOOP scored this day itself from the raw strap streams; no import covers it.
        case computed
        /// A WHOOP export covers this day and wins the dashboard merge.
        case whoopImport
        /// An Apple Health import covers this day and wins the dashboard merge.
        case appleHealth

        /// The badge shown on the By-Day card. Brand wording matches the rest of the app
        /// (SleepView "On-device"/"Whoop", Today "Apple Health"). NO em-dashes.
        var badge: String {
            switch self {
            case .computed:    return String(localized: "On-device")
            case .whoopImport: return "Whoop"
            case .appleHealth: return "Apple Health"
            }
        }

        /// The short token for the per-day strap-log diagnostic (privacy-safe; no device ids leak).
        var logToken: String {
            switch self {
            case .computed:    return "computed"
            case .whoopImport: return "imported:whoop"
            case .appleHealth: return "imported:apple"
            }
        }

        /// Resolve a day's provenance from the imported day-key sets. A WHOOP export covering the day
        /// WINS the dashboard merge over our computed row (imports win field-by-field , Repository
        /// .mergeDaily), so it takes precedence; Apple Health is next; otherwise the day is purely
        /// computed. WHOOP-over-Apple matches the merge's source priority (whoopImport 0 < appleHealth 2
        /// in DailyMetricSource.vitalPriority). Pure + set-based so it's unit-tested directly and is the
        /// SAME logic `analyzeRecent` ships. Mirrors the Android `IntelligenceEngine.daySourceToken`. (§2.6)
        static func classify(day: String, importedWhoopDays: Set<String>,
                             appleHealthDays: Set<String>) -> DaySource {
            if importedWhoopDays.contains(day) { return .whoopImport }
            if appleHealthDays.contains(day) { return .appleHealth }
            return .computed
        }
    }

    /// One day's off-actor scan output (FIX 1). Carries the pure `AnalyticsEngine.DayResult` produced by
    /// the off-main scan loop plus the pre-computed RHR floor-vs-mean diagnostic line (#691) , computed
    /// inside the detached task from pure inputs so the main actor can replay it through the
    /// MainActor-bound `diagnosticSink` in the SAME per-day order. Deliberately NOT marked `Sendable`:
    /// its `AnalyticsEngine.DayResult` member isn't formally `Sendable` either, and the per-day loop ALREADY
    /// returned a `DayResult` across the `Task.detached` boundary under this project's `minimal` strict-
    /// concurrency setting (SWIFT_STRICT_CONCURRENCY: minimal, Swift 5 mode) , this wraps the same value
    /// type the same way, so it crosses the boundary identically.
    private struct DayScan {
        let result: AnalyticsEngine.DayResult
        let rhrLine: String?
        /// #1943 measure-only bin-population line (see `SleepStager.rhrBinGateLogLine`); nil on a clean
        /// night, replayed with `rhrLine` so the two read together.
        let rhrBinLine: String?
        /// #1331 respiratory diagnostic line (see `respRateLogLine`); replayed with `rhrLine`.
        let respLine: String?
        /// CAPTURE-B (#814/#799): the resolved READ owner id this day was scored from, and how many HR rows
        /// that owner returned for the night window, carried out of the off-actor loop so the main-actor
        /// fold can emit the universal `dayOwner …` self-diagnostic line (it needs the registry active id +
        /// provenance sets, which are resolved on the main actor).
        let readOwner: String
        let hrRows: Int
        /// Sleep & Rest test-mode gate-trace + Rest sub-score lines for this day, collected off the main
        /// actor and replayed through `diagnosticSink` tagged `.sleep` in per-day order. Empty unless the
        /// Sleep mode is active (the gate is read once before the loop), so the default path is unchanged.
        let sleepTrace: [String]
        /// Steps test-mode raw-counter trace lines (5/MG cumulative @57 series + wrap-aware deltas + dropped
        /// deltas) for this day, collected off the main actor and replayed tagged `.steps` in per-day order.
        /// Empty unless the Steps mode is active (the gate is read once before the loop), so the default path
        /// is byte-identical: the trace recomputes the SAME wrap-aware sum analyzeDay already computed.
        let stepsTrace: [String]
        /// HRV test-mode nightly trace lines (per-5-min-window RMSSD by sleep stage + the whole-night vs
        /// deep-only vs last-SWS summary) for this day, collected off the main actor and replayed tagged
        /// `.hrv` in per-day order. Empty unless the HRV mode is active. (#141)
        let hrvTrace: [String]
        /// #195: the ALWAYS-ON whole-night HRV cleaning summary (`hrv diag …`), built off the main actor
        /// where `rr` is in scope and replayed through `diagnosticSink` in pass 2 (which is main-actor
        /// isolated). nil when the night has no in-sleep R-R.
        let hrvDiag: String?
        /// #103/queue-11a: the nightly SpO₂ candidate mean for this day, computed off the main actor when
        /// the SpO₂ candidate display toggle is ON. A WHOOP owner gets the `spo2_candidate_82` V18Aux
        /// byte mean (unchanged); an Oura owner gets the ring's ceiling@100 `0x6F` mean
        /// (`AnalyticsEngine.nightlySpo2CeilingMean`, queue 11a). nil when the toggle is OFF or the
        /// night has no in-band reading for its owner's device. Written to metricSeries as
        /// "spo2_candidate" under the "-noop" device ID in pass 2 — same key for both devices, since the
        /// series is always read scoped to one device's own computed ID.
        let spo2Candidate: Int?
        /// #1118: whether this night's in-sleep R-R is OVER-COUNTED (`crossSecondOverCount` /
        /// `sameSecondOverCount`) — the WHOOP-4.0 two-optical-channel artifact that inflates R-R and
        /// contaminates the displayed HRV. nil when the night has no in-sleep R-R (no HRV to caveat).
        /// Persisted to metricSeries as "hrv_rr_overcount" (1/0) in pass 2 so the HRV card can flag the
        /// reading "unverified" until the de-dup fix lands. Same verdict the always-on `hrv diag` logs.
        let hrvOverCounted: Bool?
        /// #1169 SHADOW METRIC: the primary-session MEAN resting HR (PrimarySessionRestingHR, #1174) for this
        /// day, computed off the main actor beside the shipped nightly HR FLOOR (`daily.restingHr`). nil when
        /// no session clears the coverage gate. Written to metricSeries as "rhr_primary_session" in pass 2 —
        /// instrumentation only, never shown and never fed to any score.
        let primarySessionRHR: Double?
        /// #1169 coverage inputs for the shadow mean above (valid-sample count + primary-session duration),
        /// written as "rhr_primary_session_valid_samples" / "rhr_primary_session_duration_s" in pass 2. nil
        /// in lockstep with `primarySessionRHR`.
        let primarySessionRHRCoverage: PrimarySessionRestingHR.Coverage?
        /// The share of this day's CLOCK-derived night window that carries heart rate at all (0...1), or nil
        /// when the window could not be formed. Carried out of the off-actor loop because pass 2 re-derives
        /// the Charge confidence against its own as-of baseline and needs the same coverage pass 1 scored
        /// with, and because the tier is persisted from pass 2. Confidence only — no score reads it.
        let nightCoverage: Double?
    }

    /// Exact pre-upgrade R-R-derived cells retained only while an unlabelled WHOOP 5 window is withheld.
    private struct LegacyScoreSnapshot {
        let avgHrv: Double
        let recovery: Double?
        let respRateBpm: Double?
        let avgSdnn: Double?
        let recoverySource: String?
    }

    struct Computed: Identifiable {
        let day: String
        let recovery: Double?
        let strain: Double?
        let sleepMin: Double?
        let hrv: Double?
        let rhr: Int?
        /// REAL provenance of the day's dashboard headline (computed vs an import that won the merge), so
        /// the By-Day badge is honest. Defaults to `.computed` (the engine always writes a computed row);
        /// set per day from the imported day-key sets resolved in `analyzeRecent`.
        var source: DaySource = .computed
        /// Charge (recovery) confidence for the day. Defaults `.solid` for a strap-scored night (the gauge
        /// already gates on the HRV baseline being usable); the Apple-Watch fold below sets this to the
        /// `WatchRecovery` confidence so a watch-only recovery reads "calibrating" until it has enough nights.
        var confidence: ScoreConfidence = .solid
        /// SHARED CONTRACT (engine <-> UI): the ordered "what shaped it" Charge driver list, biggest mover
        /// first. One row per term that actually fed the score (`RecoveryScorer.chargeDrivers`); empty when
        /// there is no score (cold-start) or for a non-strap row whose drivers we don't recompute. The UI
        /// renders one row per driver under the Charge ring and gates gracefully when this is empty.
        var drivers: [ChargeDriver] = []
        /// The night's skin temperature expressed as a RELATIVE deviation from the personal baseline
        /// (`RecoveryScorer.skinTempRelative`), or nil when no deviation is available. Surfaced as
        /// "+0.3 C vs your normal" with a relative tier tag; never a fake clinical absolute.
        var skinTempRel: SkinTempRelative? = nil
        var id: String { day }

        func withLegacyScore(hrv: Double, recovery: Double?) -> Computed {
            Computed(day: day, recovery: recovery, strain: strain, sleepMin: sleepMin, hrv: hrv, rhr: rhr,
                     source: source, confidence: confidence, drivers: drivers, skinTempRel: skinTempRel)
        }
    }

    /// Optional sink for the per-day scoring diagnostic, fed line-by-line into the SAME shareable strap
    /// log the user already exports (PII-scrubbed by `LiveState.append(log:)`). Defaults to nil so the
    /// engine stays testable with no UI. Each line is a concise, counts-only summary ("sleep day=…
    /// totalSleepMin=… matched=… source=…") so the next bug report ships proof of what was computed per
    /// day, addressing the project's log-failures-not-successes blind spot and the data needed to settle
    /// "Rest repeats across days". (Sleep overhaul §2.5.)
    /// `AppModel` wires it to `live.append(log:domain:)`. Each line is a concise, counts-only summary,
    /// optionally tagged with the TestDomain so the Sleep/Battery emitters land under their profile tag.
    var diagnosticSink: ((String, TestDomain?) -> Void)?

    init(repo: Repository, profile: ProfileStore, deviceId: String) {
        self.repo = repo; self.profile = profile; self.deviceId = deviceId
    }

    // NOTE (#814 union-model follow-up): the engine intentionally has NO `adoptActiveDeviceId`. Its write
    // target (`deviceId + "-noop"`) and imported-baseline read (`hist` under `deviceId`) stay STABLE on the
    // canonical "my-whoop" so a remove+re-add never orphans the computed history. The active strap's raw is
    // still read + scored per day via `resolveDayOwner` (which uses the registry's own active id), and the
    // result lands on the canonical `-noop` sibling; the Repository unions the canonical history with the
    // active strap's live data at read time.

    /// Median of a list (0 when empty) , used to denoise the 7-day resting-HR for Fitness Age.
    static func medianOf(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted(); let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    /// The per-day RHR floor-vs-mean diagnostic line (#691). NOOP's `floor` is the WHOOP-style resting
    /// HR , the lowest SUSTAINED 5-min in-bed level (SleepStager picks the min 5-min rolling-mean HR per
    /// session, the day takes the .min() across them) , whereas a "sleeping HR" app reports the night MEAN
    /// over the whole asleep span. The mean always sits at-or-above the floor, so NOOP reading lower is BY
    /// DESIGN, not a bug; logging both makes a "NOOP RHR is lower than my other app" report explainable
    /// from the strap log. `inBedBpms` is the bpm of every HR sample inside a matched in-bed session (the
    /// SAME span the floor came from, so the two numbers are directly comparable). Empty in-bed → nightMean
    /// is "nil". Counts/bpm only , no timestamps or PII. Pure so it's unit-tested directly and is the SAME
    /// line `analyzeRecent` ships. Byte-identical to the Android `rhrFloorMeanLogLine`.
    /// #1331 diagnostic line: the night's computed respiratory rate (breaths/min) or "nil".
    ///
    /// When the rate is nil the line now carries WHY, because "nil" on its own sent an investigation
    /// across two subsystems to find out. The RSA estimate needs per-beat-accurate R-R, so
    /// `HRVAnalyzer.beatValuesAreTrustworthy` refuses a stream whose intervals are not beat-to-beat
    /// measurements — and on a WHOOP 4.0 carrying the #1008/#1118 over-count that gate is what empties
    /// the card, on nearly every night, silently. Printing the fraction beside the boundary turns
    /// "Respiratory: No data" from a mystery into a reading.
    ///
    /// It distinguishes the two cases rather than asserting one: below the boundary the gate refused the
    /// R-R; at or above it the gate passed and the cause is one of the estimator's other exits (too few
    /// beats, too short a span, too coarse a grid), which this deliberately does not guess between.
    /// Omitting `beatAccurate` restores the original one-field line exactly, so a night that never
    /// reached the HRV block reads as it always did.
    ///
    /// Byte-identical to the Android `respRateLogLine`.
    nonisolated static func respRateLogLine(day: String,
                                            respRateBpm: Double?,
                                            beatAccurate: Double? = nil,
                                            rrIntegrity: String? = nil) -> String {
        let base = "resp day=\(day) rpm=\(respRateBpm.map { String(format: "%.1f", $0) } ?? "nil")"
        guard respRateBpm == nil, let beatAccurate else { return base }
        // "NaN" explicitly rather than via %.2f: C-style %f renders a non-finite as "nan" while the
        // JVM renders it "NaN", so leaving it to the formatter would make the twin lines differ on
        // exactly the input the gate treats specially. One spelling, chosen here, on both platforms.
        let acc = beatAccurate.isNaN ? "NaN" : String(format: "%.2f", beatAccurate)
        let gate = String(format: "%.2f", HRVAnalyzer.beatAccuracyMinFraction)
        let integrity = rrIntegrity ?? "unknown"
        if beatAccurate < HRVAnalyzer.beatAccuracyMinFraction {
            return "\(base) beatAccurate=\(acc)<\(gate) rrIntegrity=\(integrity) — RSA gate refused the R-R"
        }
        return "\(base) beatAccurate=\(acc)>=\(gate) rrIntegrity=\(integrity) — gate passed, cause is elsewhere"
    }

    nonisolated static func rhrFloorMeanLogLine(day: String, floor: Int, inBedBpms: [Int]) -> String {
        let meanLog: String = inBedBpms.isEmpty ? "nil"
            : String(Int((Double(inBedBpms.reduce(0, +)) / Double(inBedBpms.count)).rounded()))
        return "rhr day=\(day) floor=\(floor) nightMean=\(meanLog) inBedSamples=\(inBedBpms.count) "
            + "(floor = WHOOP-style lowest-sustained = NOOP RHR; mean = sleeping-HR-app number)"
    }

    /// #1244: one line for a day that CLEARED the ≥200-HR gate yet detected NO in-bed session, so the
    /// dashboard shows "HR tracked but no sleep". Today only the summary `sleep day=… totalSleepMin=nil`
    /// rides the log — with no clue WHY, since every other night trace (`rhr`/`rrsample`/`hrv diag`) only
    /// emits once a session exists. This names the raw inputs the stager was handed so the next capture
    /// separates the causes: `grav=0` = no motion offloaded (the in-bed detector can't gate — the WHOOP
    /// 4.0 sparse-motion path has no HR-only fallback); a large `hr` with a night still empty = coverage
    /// gap or the sleep hours fell outside `window`; `provided=` = a persisted hypnogram was (not) available.
    /// The END of the window the sleep pipeline reads for the night that finishes on `dayStart`'s day.
    ///
    /// A PAST day reads through to the next local midnight: the night may end any time before it — late
    /// sleepers, weekend lie-ins, shift workers who wake well after noon. A hard `dayStart + 18h` (6 PM)
    /// bound truncated the read at exactly 18:00 and reported a flat 18:00 wake (#500).
    ///
    /// **#500 follow-up — the half that was left broken.** TODAY kept the 18:00 cap, on the reasoning that
    /// "the store clamps to `now` anyway". That holds only for someone who wakes in the MORNING. A
    /// day-sleeper — asleep ~12:00, awake ~20:00 — is still inside today when they wake, so the cap cut the
    /// read three hours short and reported a flat 18:00 wake for the entire evening. At the next local
    /// midnight the day became PAST, the other branch took over, and the SAME night silently re-scored to
    /// the real time. That is exactly the reported symptom: *"it shows 18:00 every day no matter what time
    /// I wake up, then as soon as it hits 00:01 it updates to the actual wake time."* Not offload lag, not
    /// a stager gate, not clock drift — this bound.
    ///
    /// Today is now capped at `now`, which keeps the only property the old bound was there for — never read
    /// past the present — and is what that original comment already assumed was happening. It stops the
    /// window from asserting that nobody wakes after 6 PM.
    ///
    /// F6: `nextDayStart` is the NEXT local day's own start (23 or 25 h away on a DST day). nil keeps the
    /// fixed `dayStart + 86 400`, identical on every day without a transition.
    nonisolated static func sleepReadWindowEnd(dayStart: Int, nowLocalMidnight: Int, now: Int,
                                               nextDayStart: Int? = nil) -> Int {
        let nextMidnight = nextDayStart ?? dayStart + 86_400
        return dayStart < nowLocalMidnight ? nextMidnight : min(nextMidnight, now)
    }

    /// F6: the analysis scan's local days, NEWEST first: up to `count` days ending on the local day that
    /// contains `now`, each with its own start, next start and the UTC offset in effect at its start
    /// (`LocalDayWindows.trailingWindows`). Replaces `midnightLocal(now) - k*86400` under ONE offset, which
    /// put every day beyond a DST transition an hour off its local midnight. Identical to that arithmetic
    /// on any stretch without a transition (pinned by `LocalDayMidnightTests`).
    nonisolated static func localDayScan(now: Int, count: Int,
                                         timeZone: TimeZone = TimeZone.current) -> [LocalDayWindow] {
        LocalDayWindows(timeZone: timeZone,
                        referenceInstant: Date(timeIntervalSince1970: TimeInterval(now)))
            .trailingWindows(count: count)
    }

    // MARK: - Night coverage (a CONFIDENCE input, never a score input)

    /// Seconds BEFORE a day's local midnight the coverage window opens, and seconds after it closes:
    /// 22:00 the previous evening through 09:00, the same span `NightCoverage.lastNightWindow` states and
    /// the same span the strap log's coverage line reports.
    ///
    /// Expressed as offsets from the day's OWN local midnight (`LocalDayWindow.start`, which is DST-correct)
    /// rather than by stepping 86,400 s, so the anchor never drifts. The offsets themselves are ABSOLUTE
    /// seconds on purpose: coverage is a ratio of measured seconds to window seconds, and both sides of
    /// that ratio have to be in the same frame. On a DST morning the window is still exactly 11 h of real
    /// time, which is what "how much of it did we capture" means.
    ///
    /// A fixed, stated window rather than the detected sleep span, for the reason `NightCoverage` gives:
    /// the detected span is DERIVED from the rows whose completeness is in question, so a night that
    /// synced two hours would report a two-hour span fully covered.
    nonisolated static let nightCoverageOpensBeforeMidnight = 2 * 3_600
    nonisolated static let nightCoverageClosesAfterMidnight = 9 * 3_600

    /// The night-coverage window for a day, with the end clamped to `now` so a window still in progress is
    /// never reported as having a hole at its end that is simply the future - the one direction a coverage
    /// figure must not err in. nil when the clamp leaves nothing (the window has not opened yet).
    nonisolated static func nightCoverageWindow(dayStart: Int, now: Int) -> (start: Int, end: Int)? {
        let start = dayStart - nightCoverageOpensBeforeMidnight
        let end = min(dayStart + nightCoverageClosesAfterMidnight, now)
        guard end > start else { return nil }
        return (start, end)
    }

    /// The seconds of `window` carrying at least one HR sample, or nil with no window. DISTINCT seconds, so
    /// a stream banking several samples on one timestamp cannot report more coverage than it has - the same
    /// quantity `WhoopStore.hrCoverageSeconds` computes in SQL, taken here from the rows this pass already
    /// holds rather than paying a second read. Half-open `[start, end)`, so a fully covered window reports
    /// exactly its own length. RAW seconds, not a fraction: the fraction is formed once, by
    /// `ScoreConfidence.nightCoverageFraction`, so the engine and the persisted tier cannot disagree.
    nonisolated static func nightHrCoveredSeconds(hr: [HRSample],
                                                  window: (start: Int, end: Int)?) -> Int? {
        guard let window, window.end > window.start else { return nil }
        var seconds = Set<Int>()
        for s in hr where s.ts >= window.start && s.ts < window.end { seconds.insert(s.ts) }
        return seconds.count
    }

    /// Counts + a window length only — same privacy class as the sibling `sleep day=` line, no PII. Pure so
    /// it's unit-tested directly; byte-identical to the Android `sleepDetectNoNightLogLine`.
/// Fold the per-day diagnostic lines onto the one channel that already replays them.
    ///
    /// `hrvDiag` is not really "the HRV line" any more — it is the loop-1 diagnostic channel, replayed
    /// on the main actor by splitting on newlines. The Effort funnel rides it for the same reason the
    /// NO-NIGHT line does: built where the inputs are in scope, emitted where the sink is safe to touch.
    nonisolated static func mergedDayDiag(_ hrvDiag: String?, _ extra: [String]) -> String? {
        var parts: [String] = []
        if let hrvDiag, !hrvDiag.isEmpty { parts.append(hrvDiag) }
        parts.append(contentsOf: extra)
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    nonisolated static func sleepDetectNoNightLogLine(day: String, hrCount: Int, rrCount: Int,
                                                      respCount: Int, gravCount: Int, stepCount: Int,
                                                      providedCount: Int, windowHours: Int,
                                                      skinCount: Int) -> String {
        // `reason` names WHICH absence this is, because grav=0 is printed but its consequence is not.
        // With no motion the stager has no HR-only fallback, so no quantity of HR can stage a night — a
        // strap capability limit, not a coverage gap, and the two want completely different follow-ups.
        // With motion present the inputs were there and staging still produced nothing, which is the case
        // actually worth investigating.
        let reason = gravCount == 0 ? "no-motion" : "staged-none"
        // #1118 follow-up: name any stream that came back AT its read cap. A read that returns exactly the
        // limit is the definition of truncated everywhere else here (`full.count >= limit`), and it is the
        // one thing a reader cannot infer from the counts alone — `grav=192698` looks healthy until you
        // know the cap it is 96% of.
        //
        // GRAVITY is why this exists. HR and R-R ride a SlidingStreamWindow, which counts its own
        // truncations; gravity is a plain read with no counter at all, so a night clipped of its newest
        // motion staged badly and said nothing. That is the difference between "this release fixes your
        // night" and "your offload never ran", and a log could not tell them apart.
        var atCap: [String] = []
        // ONLY the plain reads. Gravity and skin are read whole, so a result of exactly the cap IS the
        // truncation — the same `count >= limit` test used everywhere else here, and neither stream has a
        // counter of its own, which is why this marker exists.
        //
        // HR and R-R are deliberately absent even though their counts are printed. They arrive through
        // `SlidingStreamWindow.rows`, which returns `full.filter { ts in from...to }` — a SLICE of a read
        // that usually spans more than this night. A spliced window that WAS truncated still hands back a
        // slice under the cap, so the marker would silently fail to fire: a false negative on a line whose
        // only value is that its absence means "not clipped". Their exact truncation count is already
        // printed unconditionally once per pass by `WindowedStreamPlan.logLine` (`hrTruncated=`), so
        // nothing is lost by declining to guess it per night.
        //
        // resp and steps are plain reads too, and equally judgeable, but stay unmarked on purpose: neither
        // is a staging input, so clipping one cannot be the reason a night is missing. Their counts are
        // printed as context. The marker answers "did a stream that could explain this get cut short",
        // not "was every read complete".
        if gravCount >= StreamReadCap.gravity { atCap.append("grav") }
        if skinCount >= StreamReadCap.skin { atCap.append("skin") }
        let capNote = atCap.isEmpty ? "" : " atCap=" + atCap.joined(separator: ",")
        return "sleep-detect day=\(day) NO-NIGHT hr=\(hrCount) rr=\(rrCount) resp=\(respCount) "
            + "grav=\(gravCount) skin=\(skinCount) steps=\(stepCount) provided=\(providedCount) "
            + "window=\(windowHours)h reason=\(reason)" + capNote
    }

    /// #674/#1244: the "sleep total with no matched session" divergence line. A COMPUTED day whose fresh
    /// scoring pass matched ZERO detected sleep sessions yet still carries a non-nil totalSleepMin — the
    /// value comes from a folded edited/hand-logged block (sleepEditedDaily) on a day the detector staged
    /// nothing (often a day absorbed into a neighbour's coupled window, so it never got its own pass). That
    /// total leaks to Today/Coupled while the Sleep tab (session-backed) shows nothing. `editFold` = how
    /// many edited/manual rows folded a total onto this session-less day, so the next capture proves whether
    /// it's an orphaned edit. Counts only, no PII. Pure; byte-identical to the Kotlin `sleepDivergenceLogLine`.
    nonisolated static func sleepDivergenceLogLine(day: String, totalSleepMin: Int, editFold: Int) -> String {
        return "sleep divergence day=\(day) totalSleepMin=\(totalSleepMin) matched=0 editFold=\(editFold)"
    }

    /// #1248: the device ids the banked-sleep heal (#899) must sweep — the computed-scores id AND every
    /// registered device id. A live source (an Oura ring) banks its OWN hypnogram under its OWN device id,
    /// so a computedId-only heal never sees (or collapses) those rows, and they are re-read as
    /// `providedSleep` and re-detected every pass — one night ballooned to 14 stored rows / 9 phantom
    /// "naps". The de-duplicated union, sorted for a deterministic sweep order. Pure so it's unit-tested
    /// directly; byte-identical to the Android `healDeviceIds`.
    nonisolated static func healDeviceIds(computedId: String, registeredIds: [String]) -> [String] {
        Set([computedId] + registeredIds).sorted()
    }

    /// The Saturday on-or-before a "yyyy-MM-dd" local-day string , the weekly key Fitness Age writes to.
    static func saturdayKey(onOrBefore dayStr: String) -> String {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = .current
        let fmt = DateFormatter(); fmt.calendar = cal; fmt.timeZone = cal.timeZone
        fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.dateFormat = "yyyy-MM-dd"
        guard let d = fmt.date(from: dayStr) else { return dayStr }
        let back = cal.component(.weekday, from: d) % 7   // Sat(7)→0, Sun(1)→1 … Fri(6)→6
        let sat = cal.date(byAdding: .day, value: -back, to: d) ?? d
        return fmt.string(from: sat)
    }

    /// Assess Fitness Age readiness from `gateDays` (the merged last-7 the readiness card counts) and, when
    /// ready, build the fitness_age (+ optional vo2max) points for `satKey`. Empty when not ready. The
    /// SINGLE source of the gate + compute , shared by the recompute pass and the manual "refresh Fitness
    /// Age" button so the two can never drift. Profile passed as primitives (no cross-actor object read).
    /// Mirrors the Android `IntelligenceEngine.fitnessAgeRows`.
    static func fitnessAgeRows(
        gateDays: [DailyMetric], age: Int, sex: String, waistCm: Double, heightCm: Double, weightKg: Double,
        computedId: String, satKey: String,
        // O7: each gate day's MEASURED waking resting HR (`WakingRestingHR.metricKey`), by day. A day
        // without one falls back to its sleep RHR + the documented offset (`WakingRestingHR.resolve`).
        wakingRhrByDay: [String: Double] = [:]
    ) -> [MetricPoint] {
        // The readiness gate still counts SLEEP-RHR nights (what the Health card counts), but the value fed
        // to Nes / Uth is the WAKING resting HR those formulas were fitted on (O7): the sleep figure runs
        // ~5–10 bpm lower, which read Fitness Age ~4 years young and VO₂max ~15% high.
        let rhrs = gateDays.compactMap { $0.restingHr }.map(Double.init)
        let rhrDays = gateDays.filter { $0.restingHr != nil }
        let wakingDays: [(daytime: Double?, sleep: Double?)] = rhrDays.map { (d: DailyMetric) in
            let sleep: Double? = d.restingHr.map { Double($0) }
            return (daytime: wakingRhrByDay[d.day], sleep: sleep)
        }
        let wakingRHR: Double? = WakingRestingHR.typical(wakingDays)
        // ACTIVE DAY (review S10) = a day with a detected workout OR an Effort of at least
        // `fitnessAgeActiveDayMinStrain`. The old `strain >= 30` was set on the pre-calibration Effort scale;
        // on the current scale almost every worn day clears 30 (a desk day now lands ≤ 30, a walking day
        // ~40–50, training ≥ 55), so the PA index read every wearer as active 7 days a week.
        let strains = gateDays
            .filter { d in (d.exerciseCount ?? 0) > 0 || (d.strain ?? 0) >= Self.fitnessAgeActiveDayMinStrain }
            .compactMap { $0.strain }
        let meanStrain = strains.isEmpty ? 0 : strains.reduce(0, +) / Double(strains.count)
        let waist: Double? = waistCm > 0 ? waistCm : nil
        let ready = FitnessAgeEngine.assessReadiness(
            hasAge: age > 0, hasSex: !sex.isEmpty,
            rhrDays: rhrs.count, activityDays: gateDays.compactMap { $0.strain }.count,
            hasHeightWeight: heightCm > 0 && weightKg > 0, hasWaist: waist != nil)
        guard ready.canCompute, let wakingRHR,
              let res = FitnessAgeEngine.compute(
                age: Double(age), sex: sex,
                restingHR: wakingRHR,
                paIndex: FitnessAgeEngine.physicalActivityIndexFromStrain(
                    activeDaysPerWeek: strains.count, meanActiveStrain: meanStrain),
                waistCm: waist) else { return [] }
        var rows = [MetricPoint(day: satKey, key: "fitness_age", value: res.fitnessAge)]
        // #1391: offer a VO₂max even without a waist. res.vo2max is the Nes 2011 waist-based estimate (nil
        // when no waist is set). Fall back to the Uth 2004 HR-ratio estimate (15.3·HRmax/RHR — waist-free,
        // the SAME formula the calorie path already uses), so any user past the age+RHR fitness-age gate gets
        // a (rougher) VO₂max instead of a blank. HRmax via the shared Tanaka estimator (no HR history here →
        // age-predicted); RHR = the same WAKING median the Nes value used (O7). Both persist under
        // "vo2max_est"; the card labels it "Estimated". Mirrors the Android twin.
        let vo2 = res.vo2max
            ?? Calories.vo2maxFor(hrmax: StrainScorer.estimateHRmax([], age: Double(age)).0, restingHR: wakingRHR)
        if let v = vo2 { rows.append(MetricPoint(day: satKey, key: "vo2max_est", value: v)) }
        return rows
    }

    /// Effort at/above which a gate day counts as ACTIVE for the Fitness Age PA index even without a detected
    /// workout (S10). Between a walking day (~40–50) and a training day (≥ 55) on the current Effort scale.
    static let fitnessAgeActiveDayMinStrain: Double = 50

    /// Method metadata for a newly computed VO₂max point. Empty when `points` contains no VO₂max value.
    /// Method selection is captured at compute time; UI readers must never reconstruct it from today's
    /// profile because changing/removing a waist is a legitimate transition between estimators.
    static func vo2MaxProvenance(
        points: [MetricPoint], waistCm: Double
    ) -> [ScoreInputProvenanceRow] {
        guard let point = points.first(where: { $0.key == "vo2max_est" }) else { return [] }
        return [ScoreInputProvenanceRow(
            day: point.day,
            key: point.key,
            sourceId: Vo2MaxEstimator.forWaistCm(waistCm).rawValue
        )]
    }

    /// Manual "refresh Fitness Age" (the button on the not-ready card): recompute the weekly Fitness Age NOW
    /// from the PERSISTED merged daily history , NO raw-HR rescoring , and upsert it. Same gate
    /// (`fitnessAgeRows`) + date/window logic as the recompute pass, so it reads exactly what the readiness
    /// card shows. Light + works offline (stored data only). Returns true if a value was written. Mirrors
    /// the Android `recomputeFitnessAgeOnly`.
    func recomputeFitnessAgeOnly(maxDays: Int = 21) async -> Bool {
        guard let store = await repo.storeHandle() else { return false }
        let computedId = deviceId + "-noop"
        let now = Int(Date().timeIntervalSince1970)
        // F6: the same per-day local scan the recompute pass walks, so the keys match its window exactly.
        let scan = Self.localDayScan(now: now, count: maxDays)
        let scanKeys = scan.map {
            AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970), offsetSec: $0.utcOffsetSeconds)
        }
        let newestDay = scanKeys.first ?? Repository.localDayKey(Date())
        let oldestDay = scanKeys.last ?? newestDay
        let gate7 = Array((await repo.dailyMetrics(fromDay: oldestDay, toDay: newestDay))
            .sorted { $0.day < $1.day }.suffix(7))
        // O7: the stored per-day waking resting HR for the gate days (absent days fall back per day).
        var wakingByDay: [String: Double] = [:]
        for p in (try? await store.metricSeries(deviceId: computedId, key: WakingRestingHR.metricKey,
                                                from: oldestDay, to: newestDay)) ?? [] {
            wakingByDay[p.day] = p.value
        }
        let rows = Self.fitnessAgeRows(
            gateDays: gate7, age: profile.age, sex: profile.sex, waistCm: profile.waistCm,
            heightCm: profile.heightCm, weightKg: profile.weightKg, computedId: computedId,
            satKey: Self.saturdayKey(onOrBefore: newestDay), wakingRhrByDay: wakingByDay)
            .filter { $0.key != "vo2max_est" }
        if !rows.isEmpty {
            try? await store.persistMetricSeriesWithProvenance(
                points: rows,
                provenance: Self.vo2MaxProvenance(points: rows, waistCm: profile.waistCm),
                deviceId: computedId
            )
        }
        return !rows.isEmpty
    }

    /// UserDefaults flag guarding the one-shot #313 full-history Effort rescore (below). Set once the
    /// pass completes so it never re-runs.
    ///
    /// `nonisolated` so the re-arm below (and the restore path that calls it) can reach it off the
    /// main actor — a `String` is Sendable, so this is the same shape as `rescoreChunkDays`.
    nonisolated static let effortRescoreFlagKey = "intelligence.effortRescore.v313.done"

    /// The newest day the resumable Effort rescore has finished, "yyyy-MM-dd". Twin of
    /// `nightlyMetricsRescoreWatermarkKey`; versioned with the flag above.
    nonisolated static let effortRescoreWatermarkKey = "intelligence.effortRescore.v313.completedThrough"

    /// Whether an Effort-rescore attempt is running, so the launch call and the steady-state loop
    /// never overlap (the nightly pass's `nightlyRescoreRunning` twin).
    private var effortRescoreRunning = false

    /// One-shot, on-upgrade FULL-history Effort rescore (#313 PART B). The Effort hero gauge + numbers
    /// moved from the old 0–21 axis to NOOP's own 0–100 axis. On-device computed rows since v2.6.1
    /// already store 0–100, but rows the engine computed on an OLDER build (capped at `maxDays` per run,
    /// so deep history was never revisited) may still hold 0–21 strain.
    ///
    /// The SAFE fix is to recompute strain FROM SOURCE for every day with raw HR , those regenerate at
    /// 0–100 with NO double-rescale risk , rather than a blind `strain*21→100` multiply that would
    /// double-rescale the large population already on 0–100 (→ ~0–476). We do that by running the normal
    /// `analyzeRecent` once with the `maxDays` cap lifted to the full history, then persist a flag so it
    /// runs exactly once. IMPORTED rows are never rewritten here (the engine only ever writes under the
    /// "-noop" computed source) , those are handled by re-import. A day already on 0–100 is recomputed
    /// from the same raw HR and lands on 0–100 again: UNCHANGED axis (verified by test).
    ///
    /// NEVER CONSUMED AGAINST AN EMPTY STORE. On a reinstall UserDefaults and the database are both
    /// empty, and the launch cascade fires this ~6 s in — over nothing. It used to mark itself done
    /// anyway, so the history the user imports or syncs minutes later was never re-axed, and nothing
    /// re-armed it (`importWhoop` only refreshed, and the flag is not in the `.noopbak` whitelist).
    /// A store with no raw HR now returns WITHOUT marking, and `rearmOneShotHistoryPasses` clears the
    /// flag when a restore or a WHOOP archive import lands.
    ///
    /// CHUNKED, RESUMABLE AND CANCELLABLE, like the nightly pass. It used to be one unchunked
    /// 4000-day main-actor call with no cancellation check that only marked its flag at the very end,
    /// so on a large library it restarted from zero every launch, never finished, and starved the
    /// resumable nightly pass queued behind it (BLE decode shares the main thread, so it stalled
    /// syncing too). It now walks `rescorePlan`'s chunks oldest-first against its own watermark, is
    /// clamped to the first raw HR sample, and honours cancellation.
    func runEffortRescoreIfNeeded(historyDays: Int = 4000) async {
        guard !UserDefaults.standard.bool(forKey: Self.effortRescoreFlagKey) else { return }
        guard !effortRescoreRunning else { return }
        effortRescoreRunning = true
        defer { effortRescoreRunning = false }
        guard let store = await repo.storeHandle() else { return }   // no store yet → retry next tick
        let firstHrTs: Int? = try? await store.hrFirstTs()
        // Nothing to re-axe: skip WITHOUT marking, so the pass still runs over history that lands later.
        guard firstHrTs != nil else { return }

        let now = Int(Date().timeIntervalSince1970)
        let days: [(key: String, asOf: Int)] = Self.localDayScan(now: now, count: historyDays).reversed().map {
            (key: AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970), offsetSec: $0.utcOffsetSeconds),
             asOf: Int($0.nextStart.timeIntervalSince1970) - 1)
        }
        let completedThrough = UserDefaults.standard.string(forKey: Self.effortRescoreWatermarkKey)
        let plan = Self.rescorePlan(oldestFirst: days, firstDataAsOf: firstHrTs,
                                    completedThrough: completedThrough, chunkDays: Self.rescoreChunkDays)
        // Same publish policy as the nightly pass: historical chunks don't each reload the dashboard
        // caches; the walk reloads once when it ends — or stops.
        var historicalUnpublished = false
        for chunk in plan.historical {
            guard !Task.isCancelled, await waitForIdlePass(),
                  await analyzeRecent(maxDays: chunk.maxDays, force: true, asOf: chunk.asOf) else {
                if historicalUnpublished { await repo.refresh() }
                return
            }
            historicalUnpublished = true
            UserDefaults.standard.set(chunk.newestDay, forKey: Self.effortRescoreWatermarkKey)
        }
        if historicalUnpublished { await repo.refresh() }
        if plan.finalDays > 0 {
            guard !Task.isCancelled, await waitForIdlePass(),
                  await analyzeRecent(maxDays: plan.finalDays) else { return }
        }
        UserDefaults.standard.set(true, forKey: Self.effortRescoreFlagKey)
        UserDefaults.standard.removeObject(forKey: Self.effortRescoreWatermarkKey)
    }

    /// Every one-shot full-history flag, plus the two resumable passes' watermarks. Cleared together
    /// by `rearmOneShotHistoryPasses`.
    nonisolated static var oneShotHistoryDefaultsKeys: [String] {
        [effortRescoreFlagKey, effortRescoreWatermarkKey,
         nightlyMetricsRescoreFlagKey, nightlyMetricsRescoreWatermarkKey,
         timestampHealFlagKey]
    }

    /// RE-ARM the one-shot full-history passes because a body of history just LANDED.
    ///
    /// The three passes are each guarded by a persisted "done" flag, and every one of them is a no-op
    /// on an empty database. A reinstall (or any fresh install) therefore runs them over nothing —
    /// and while each of them now declines to mark itself done over an empty store, a store that was
    /// merely SMALL when they ran is a second way to consume them: they complete honestly over the
    /// few days present, and the 4000-day history the user restores or imports minutes later is never
    /// re-axed, never re-scored under the nightly rework, and never purged of bad-clock rows. The
    /// level ledger then freezes its baselines off that un-re-scored history.
    ///
    /// So both paths that can land a whole history at once — a `.noopbak` restore (`DataBackup`) and
    /// a WHOOP archive import (`AppModel.importWhoop`) — clear the flags AND the watermarks, and the
    /// steady-state loop picks the passes up again on its next tick. Clearing a watermark alongside
    /// its flag is required: a stale watermark would make the re-armed pass skip everything up to it.
    ///
    /// `nonisolated` so the restore path (a plain static, off the main actor) can call it.
    nonisolated static func rearmOneShotHistoryPasses(defaults: UserDefaults = .standard) {
        for key in oneShotHistoryDefaultsKeys { defaults.removeObject(forKey: key) }
    }

    /// One-shot, on-upgrade FULL-history re-score for the nightly-metrics rework (HR-settled sleep onset/wake,
    /// last-deep-run resting HR + HRV, spectral sleep-only respiration, all main-night only). Those change what
    /// every banked night's session bounds and physiology SHOULD be, but a normal pass only revisits the last
    /// `maxDays`, so deep history would keep the old values and the personal baselines would fold two recipes
    /// together. BUMP THE VERSION SUFFIX whenever a later change to the nightly sleep/physiology recipe must
    /// reach history too — a new key is what makes the pass run again. Same shape and retry rule as the
    /// Effort rescore above; a moved onset re-banks under a new startTs and the #899 overlap heal retires the
    /// stale row, exactly as a drifted onset always has.
    ///
    /// v2 (review fixes S1–S9 + the Effort zone-1 gate and the exact ln-RMSSD Charge baseline): read-window-
    /// independent onset/wake trim on the night's first/last run only, the restored 1.30 quiescent band for
    /// long runs, per-night as-of personal sleep-HR baseline, overlap-matched sleep edits, ≥ 2-block deep
    /// resting HR, pooled physiology on bridged nights, linear-detrend respiration, the in-bed waking-RHR/NEAT
    /// mask. A device that already ran v1 runs the full-history pass once more. KEEP IN STEP with
    /// `LevelLedger.currentEpoch` (2): the ledger rebuilds once per epoch after THIS flag is set.
    /// `nonisolated` so `rearmOneShotHistoryPasses` (and the restore path behind it) can reach it off
    /// the main actor — a `String` is Sendable.
    nonisolated static let nightlyMetricsRescoreFlagKey = "intelligence.nightlyMetricsRescore.v2.done"

    ///
    /// THE FLAG IS SET ONLY WHEN THE FULL-HISTORY PASS ITSELF RAN. It used to be set whenever `computing`
    /// read false afterwards — so a call that found another pass holding the lock handed its request to
    /// that pass's re-arm (which re-runs at the RUNNING pass's window, 21 days, not the full history), and
    /// a call with no store yet returned at once: either way the flag went up over a history that was never
    /// re-scored, and the level ledger, which waits on this flag, froze the old figures for good. Now a pass
    /// in flight is WAITED FOR (every 2 s, up to ten minutes), and only `analyzeRecent` reporting that it
    /// passed its gates and completed sets the flag.
    ///
    /// RESUMABLE, IN CHUNKS FROM THE OLDEST DAY. One 4000-day pass that the system killed or suspended
    /// halfway started again from scratch on the next launch, and on a big history might never finish.
    /// History is now re-scored `rescoreChunkDays` at a time, OLDEST FIRST (`analyzeRecent(asOf:)` bounds
    /// every window of a chunk to it), and after each chunk the newest day it covered is persisted
    /// (`nightlyMetricsRescoreWatermarkKey`); a later attempt skips everything up to it. Oldest first so
    /// each chunk's point-in-time baselines already fold re-scored nights. The last piece, ending today, is
    /// an ordinary pass.
    ///
    /// ONE MORE RECENT PASS BEFORE THE FLAG. Each night's personal sleep-HR baseline is taken from the
    /// resting HRs banked BEFORE the pass read them — the old recipe's, for the nights it is re-scoring. The
    /// next forced pass re-trims the last few weeks against the re-scored ones, so a day the level ledger
    /// froze at the epoch adoption (which waits on this flag) would stop matching its own night. A forced
    /// `rescoreRecentDays` pass therefore runs after the full history and BEFORE the flag; the flag goes up
    /// only when both ran.
    ///
    /// RETRIED WITHIN THE SESSION: the app's steady-state loop calls this on every tick while the flag is
    /// unset; `nightlyRescoreRunning` keeps two attempts from overlapping.
    ///
    /// Returns true when the flag was set by this call, so the caller can reload what waits on it.
    @discardableResult
    func runNightlyMetricsRescoreIfNeeded(historyDays: Int = 4000) async -> Bool {
        guard !UserDefaults.standard.bool(forKey: Self.nightlyMetricsRescoreFlagKey) else { return false }
        guard !nightlyRescoreRunning else { return false }
        nightlyRescoreRunning = true
        defer { nightlyRescoreRunning = false }
        guard let store = await repo.storeHandle() else { return false }

        let now = Int(Date().timeIntervalSince1970)
        let firstHrTs: Int? = try? await store.hrFirstTs()
        // NOTHING TO RE-SCORE: skip WITHOUT marking. On a reinstall the database is empty when the
        // launch cascade fires this, `rescorePlan` returns an empty plan, and the trailing recent pass
        // would still complete over nothing and set the flag — burning the one-shot before the user's
        // history ever arrived, with the level ledger then freezing its baselines off it.
        guard firstHrTs != nil else { return false }
        let days: [(key: String, asOf: Int)] = Self.localDayScan(now: now, count: historyDays).reversed().map {
            (key: AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970), offsetSec: $0.utcOffsetSeconds),
             asOf: Int($0.nextStart.timeIntervalSince1970) - 1)
        }
        let completedThrough = UserDefaults.standard.string(forKey: Self.nightlyMetricsRescoreWatermarkKey)
        let plan = Self.rescorePlan(oldestFirst: days, firstDataAsOf: firstHrTs,
                                    completedThrough: completedThrough, chunkDays: Self.rescoreChunkDays)
        // PERF: a historical chunk no longer reloads the dashboard caches itself (~30 full-history
        // refreshes on a long history, one per chunk, each over caches no screen shows the old days of).
        // The engine reads the store directly, never those caches, so the chunks score exactly as before;
        // the caches are reloaded ONCE when the historical walk ends — or stops — below.
        var historicalUnpublished = false
        for chunk in plan.historical {
            guard await waitForIdlePass(),
                  await analyzeRecent(maxDays: chunk.maxDays, force: true, asOf: chunk.asOf) else {
                if historicalUnpublished { await repo.refresh() }
                return false
            }
            historicalUnpublished = true
            UserDefaults.standard.set(chunk.newestDay, forKey: Self.nightlyMetricsRescoreWatermarkKey)
        }
        if historicalUnpublished { await repo.refresh() }
        if plan.finalDays > 0 {
            guard await waitForIdlePass() else { return false }
            guard await analyzeRecent(maxDays: plan.finalDays) else { return false }
            if let today = days.last?.key {
                UserDefaults.standard.set(today, forKey: Self.nightlyMetricsRescoreWatermarkKey)
            }
        }
        // The recent pass against the re-scored resting HRs (see above), then the flag.
        guard await waitForIdlePass() else { return false }
        guard await analyzeRecent(maxDays: Self.rescoreRecentDays, force: true) else { return false }
        UserDefaults.standard.set(true, forKey: Self.nightlyMetricsRescoreFlagKey)
        UserDefaults.standard.removeObject(forKey: Self.nightlyMetricsRescoreWatermarkKey)
        return true
    }

    /// Waits for a pass in flight (every 2 s, up to `oneShotWaitSeconds`). False when one is still running
    /// after the wait, or on cancellation.
    private func waitForIdlePass() async -> Bool {
        var waited = 0
        while computing, waited < Self.oneShotWaitSeconds, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            waited += 2
        }
        return !computing && !Task.isCancelled
    }

    /// The newest day the resumable full-history rescore has finished, "yyyy-MM-dd". Versioned with the
    /// flag: a new rescore version starts from nothing.
    nonisolated static let nightlyMetricsRescoreWatermarkKey = "intelligence.nightlyMetricsRescore.v2.completedThrough"

    /// Days per historical chunk of the full-history rescore.
    nonisolated static let rescoreChunkDays = 120

    /// The recent pass that ends the full-history rescore (see `runNightlyMetricsRescoreIfNeeded`): the
    /// ~21 nights the next forced pass would re-trim, with room to spare.
    nonisolated static let rescoreRecentDays = 45

    /// Whether a rescore attempt is running, so the launch call and the steady-state loop never overlap.
    private var nightlyRescoreRunning = false

    /// One historical chunk of the full-history rescore: `maxDays` days ending on `newestDay`, scored
    /// `asOf` the last second of that day.
    struct RescoreChunk: Equatable {
        let maxDays: Int
        let asOf: Int
        let newestDay: String
    }

    /// What is left of the full-history rescore. `oldestFirst` is every day of the history window (its key
    /// and the last second of the day), oldest first, ending today. Days that end before the first raw HR
    /// (`firstDataAsOf`; nil = no HR at all, nothing to do) and days up to `completedThrough` are dropped;
    /// the rest are cut into `chunkDays` chunks from the oldest, and the LAST piece — at most `chunkDays`,
    /// ending today — is left to an ordinary pass (`finalDays`, 0 when nothing is left). Pure.
    nonisolated static func rescorePlan(oldestFirst: [(key: String, asOf: Int)], firstDataAsOf: Int?,
                                        completedThrough: String?,
                                        chunkDays: Int) -> (historical: [RescoreChunk], finalDays: Int) {
        guard let first = firstDataAsOf else { return ([], 0) }
        var remaining = oldestFirst.filter { day in
            day.asOf >= first && (completedThrough.map { day.key > $0 } ?? true)
        }
        let size = Swift.max(chunkDays, 1)
        var historical: [RescoreChunk] = []
        while remaining.count > size {
            let chunk = remaining.prefix(size)
            if let newest = chunk.last {
                historical.append(RescoreChunk(maxDays: chunk.count, asOf: newest.asOf, newestDay: newest.key))
            }
            remaining.removeFirst(size)
        }
        return (historical, remaining.count)
    }

    /// How long a one-shot full-history pass waits for a pass already in flight before giving up until
    /// the next launch.
    static let oneShotWaitSeconds = 600

    /// When the store was last known to be fully analysed: an `analyzeRecent` pass completed, or a
    /// post-offload pass found nothing new to score. The level ledger writes a PAST day at its deadline
    /// only once this is later than that deadline — a day the app was not opened on must wait for the
    /// sync that carries its night, not be written at launch from whatever the store held before it.
    static let lastCompletedAnalysisKey = "intelligence.lastCompletedAnalysisAt.v1"

    static var lastCompletedAnalysisAt: Date? {
        let t = UserDefaults.standard.double(forKey: lastCompletedAnalysisKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private static func noteAnalysisCurrent() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCompletedAnalysisKey)
        noteLastNightsScored()
    }

    /// When LAST NIGHT was last scored and saved: a full pass, or the newest days on their own. What the
    /// morning waits for; the days before it are `lastCompletedAnalysisAt`'s.
    static let lastNightsScoredKey = "intelligence.lastNightsScoredAt.v1"

    static var lastNightsScoredAt: Date? {
        let t = UserDefaults.standard.double(forKey: lastNightsScoredKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : lastCompletedAnalysisAt
    }

    private static func noteLastNightsScored() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastNightsScoredKey)
    }

    /// Whether last night may still change through a pass in flight.
    var scoringLastNight: Bool { computing && !onlyOlderDaysLeft }

    /// The day's owner, unless the heart rate of its night lies under another WHOOP of the wearer.
    ///
    /// The heart rate chart draws every registered WHOOP together, the scoring reads ONE. After a strap is
    /// paired anew, a night recorded under the other entry was plain to see and never scored. It moves only when
    /// the owner has next to none of the night and the other entry has it; a locked choice is never touched.
    nonisolated static func nightOwner(day: String, dayOwner: String, dayStart: Int, store: WhoopStore,
                                       devices: [PairedDevice], registry: DeviceRegistryStore) async -> String {
        // Never from a ring or a watch the wearer made the source of the day.
        guard dayOwner == Repository.whoopSource
                || devices.first(where: { $0.id == dayOwner })?.brand.caseInsensitiveCompare("WHOOP") == .orderedSame
        else { return dayOwner }
        let whoops = ([dayOwner] + devices.filter { $0.brand.caseInsensitiveCompare("WHOOP") == .orderedSame }
            .map(\.id) + [Repository.whoopSource]).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        guard whoops.count > 1 else { return dayOwner }
        guard (try? registry.dayOwner(day))?.deviceId == nil else { return dayOwner }
        var rows: [(id: String, count: Int)] = []
        for id in whoops {
            let count = (try? await store.hrFingerprint(deviceId: id, from: dayStart - 2 * 3_600,
                                                        to: dayStart + 7 * 3_600))?.count ?? 0
            rows.append((id, count))
        }
        return pickNightOwner(dayOwner: dayOwner, rows: rows)
    }

    /// `rows`: heart-rate rows per WHOOP over 22:00–07:00. Pure.
    nonisolated static func pickNightOwner(dayOwner: String, rows: [(id: String, count: Int)]) -> String {
        let own = rows.first { $0.id == dayOwner }?.count ?? 0
        guard let best = rows.max(by: { $0.count < $1.count }), best.id != dayOwner,
              best.count >= minHrSamples, own * 10 < best.count else { return dayOwner }
        return best.id
    }

    /// UserDefaults flag guarding the one-shot #547 implausible-timestamp DB heal (below). Set once the
    /// heal completes so it never re-runs.
    /// `nonisolated` so `rearmOneShotHistoryPasses` can reach it off the main actor.
    nonisolated static let timestampHealFlagKey = "intelligence.timestampHeal.v547.done"

    /// #547 RE-POLLUTION re-arm: a one-shot heal isn't enough when a strap with a WANDERING clock keeps
    /// re-sending bad-dated records across syncs. Whenever a sync's ingest gate drops implausible records
    /// (the strap demonstrably has a bad clock THIS session), `BLEManager` sets this pending flag so the
    /// next analyze tick re-runs the purge , clearing any pollution that slipped in on an OLDER build whose
    /// gate was weaker, rather than permanently gating behind the one-shot `done` flag. Cleared once the
    /// re-heal runs. Pure UserDefaults so the BLE layer can set it without an engine reference.
    static let timestampHealPendingKey = "intelligence.timestampHeal.v547.pending"

    /// Mark the #547 heal as needing a re-run because a sync just dropped implausible (bad-clock) records.
    /// Called from `BLEManager.exitBackfilling` (no engine handle there); the next `runTimestampHealIfNeeded`
    /// honours it even after the one-shot `done` flag is set.
    static func requestTimestampReheal() {
        UserDefaults.standard.set(true, forKey: timestampHealPendingKey)
    }

    /// One-shot, on-upgrade heal of a database polluted by a bad-clock strap (#547, pikapik). The ingest
    /// gate now keeps garbage-timestamped records out, but a user who synced on an older build already has
    /// rows dated to scattered garbage (far-past, a bogus 2027, FUTURE dates) , which made one ~12h block
    /// re-attribute to every day (the repeated totalSleepMin=721 across many days) and a future row surface
    /// as the Today "last night" carry-over. This purges those rows ONCE, then rescores from the surviving
    /// real raw data so the genuine days recompute cleanly. Idempotent (a clean DB deletes nothing) and
    /// re-running is harmless, but a persisted flag skips it on every later launch. Runs BEFORE the normal
    /// `analyzeRecent` loop so the rescore it triggers operates on an already-cleaned DB.
    func runTimestampHealIfNeeded(historyDays: Int = 4000) async {
        // Run when the one-shot heal hasn't run yet OR a sync just flagged a re-heal (#547 re-pollution): a
        // wandering-clock strap re-sends bad-dated records across syncs, so a single on-upgrade pass can't
        // be the only line of defence. The pending flag is cleared below once the re-heal completes.
        let pending = UserDefaults.standard.bool(forKey: Self.timestampHealPendingKey)
        guard pending || !UserDefaults.standard.bool(forKey: Self.timestampHealFlagKey) else { return }
        guard let store = await repo.storeHandle() else { return }   // no store yet → retry next launch
        // AN EMPTY STORE CANNOT CONSUME THE ONE-SHOT. A reinstall runs this ~6 s after launch over a
        // database with nothing in it: the heal deletes nothing, `didChange` is false, and the flag
        // used to go up regardless — so the bad-clock rows in the history the user restores or syncs
        // minutes later were never purged. Skip without marking; `rearmOneShotHistoryPasses` and the
        // steady-state loop bring it back.
        let healFirstHrTs: Int? = try? await store.hrFirstTs()
        guard healFirstHrTs != nil else { return }
        let result: WhoopStore.TimestampHealResult
        do {
            result = try await store.healImplausibleTimestamps()
        } catch {
            NSLog("IntelligenceEngine: timestamp heal (#547) FAILED , \(error); will retry next launch")
            return   // leave the flag unset so a transient failure retries
        }
        if result.didChange {
            diagnosticSink?("Heal(#547): purged \(result.rawRowsDeleted) raw + \(result.computedRowsDeleted) computed row(s) with implausible (bad-clock) timestamps; rescoring the real days.", nil)
            // Recompute the affected real days from the surviving raw rows so the polluted (e.g. 721)
            // blocks regenerate cleanly. The dashboard refresh happens inside analyzeRecent on persist.
            await analyzeRecent(maxDays: historyDays)
            // Only mark done once the rescore actually ran (wasn't skipped by a concurrent tick holding
            // the `computing` lock), so a skipped pass retries next launch , correctness over a one-time cost.
            guard !computing else { return }
        }
        UserDefaults.standard.set(true, forKey: Self.timestampHealFlagKey)
        // Clear the re-pollution request now that this re-heal has run , a future bad-clock sync re-arms it.
        UserDefaults.standard.set(false, forKey: Self.timestampHealPendingKey)
    }

    /// Compute on-device scores for each of the last `maxDays` that actually has raw HR data.
    /// Personal baselines (HRV / resting HR) are folded from the imported history, so even the first
    /// live night can be scored against your norm.
    ///
    /// Returns TRUE ONLY WHEN THE PASS RAN: past every gate below, through to the end. False when it was
    /// dropped for a pass in flight, had no store, or was skipped as unchanged — so a one-shot caller can
    /// tell a pass that happened from one that did not.
    ///
    /// `asOf` — A HISTORICAL WINDOW, for the resumable one-shot rescore (`runNightlyMetricsRescoreIfNeeded`).
    /// The pass runs exactly as if the clock read `asOf`: the scan is the `maxDays` local days ending on the
    /// day that contains it, and EVERY window derived from `now` (the stream reads, the detected-workout
    /// delete, the sleep-session heal, the stale-day eviction, the steps and day-cycle phases) is bounded by
    /// it, so a chunk of old history is re-scored without touching the days after it. What describes the
    /// store AS A WHOLE is left alone by such a pass: the idle-tick watermark, "last completed analysis",
    /// the background-rescore debt and cost, the published `results`, and the in-memory day cache. Nil (the
    /// default) is the normal pass, byte-identical to before.
    @discardableResult
    func analyzeRecent(maxDays: Int = 21, force: Bool = true, skipIfUnchanged: Bool = false,
                       asOf: Int? = nil, recentOnly: Bool = false) async -> Bool {
        let historical = asOf != nil
        // `recentOnly`: the same pass over fewer days. The personal traits (sleep need, regularity, usual
        // bedtime, skin temperature anchor) are still learned over the normal window, and nothing that describes
        // the whole window (watermark, "last completed analysis", weekly figures) is written.
        let partial = historical || recentOnly
        // #899-A: a concurrent pass already holds the lock. A NON-forced idle tick is safe to drop (the
        // in-flight pass already covers the same window). But a FORCED call is a real update path (a
        // post-backfill rescore after a sync) , dropping it would leave a freshly-synced night unscored
        // until the next cycle. Re-arm instead: flag it so the running pass's `defer` re-invokes once.
        // A HISTORICAL chunk does not re-arm: its caller waits and retries it itself.
        guard !computing else { if force && !historical { pendingForcedRescore = true }; return false }
        guard let store = await repo.storeHandle() else { note = String(localized: "No on-device store yet."); return false }
        guard let hrvCfg = Baselines.metricCfg["hrv"],
              let rhrCfg = Baselines.metricCfg["resting_hr"],
              let respCfg = Baselines.metricCfg["resp"],
              let skinCfg = Baselines.metricCfg["skin_temp"] else { return false }

        // #836 (idle-tick gate): re-scoring a 21-day window re-reads ~21×54 h of raw data and re-runs
        // analyzeDay over it. After a big Apple Health import (a reporter's: 2.1 M rows, ~190 k HR/day) that
        // is multi-second, memory-heavy work, and the 15-minute steady-state tick (AppModel) repeats it
        // every tick even when NOTHING new landed — the ongoing lag/crash in #836. A cheap whole-history HR
        // fingerprint (HR count+maxTs plus indexed row frontiers, no rows materialized) lets a NON-forced
        // caller short-circuit when the raw streams are unchanged since the last successful run. All-or-nothing: it
        // never produces a PARTIAL pass, so the window-wide reconciliation (stale-day eviction, detected-
        // workout delete) is untouched and no computed history is dropped. Every real update path (sync
        // backfill, import, sleep/workout edit, baseline recalibrate, timestamp heal) calls with the default
        // `force: true` and always rescores, so a skipped tick can never hide new data.
        // #1392: fingerprint raw scoring streams ACROSS ALL DEVICES, not the engine's construction-time
        // `deviceId` (a `let` pinned to "my-whoop", never re-pointed when the active strap changes). On an
        // Oura / Apple Watch / re-added-WHOOP install the per-device read returned 0, so this gate never
        // fired and a night finishing after launch stayed unscored until relaunch. Scoring below still reads
        // the registry's ACTIVE device (`owner`); only this change-detector needed to be cross-device.
        let wmKey = (try? await store.analysisFingerprint()) ?? ""
        // #1538: read the stored watermark ONCE for both gates and the attribution line below. There is no
        // suspension point between them, so the three reads this replaces could not disagree — but the log
        // line asserting `newData` and the gate deciding whether to run must be the SAME comparison by
        // construction, not by the reader checking for an `await`. Twin of the Android AppViewModel hoist.
        let storedWatermark = UserDefaults.standard.string(forKey: Self.analyzeWatermarkKey)
        if !force, !historical, !wmKey.isEmpty, storedWatermark == wmKey {
            return false
        }
        // #1196/#1146: a FORCED post-offload pass can opt into the same fingerprint gate. An empty/duplicate
        // offload (fingerprint already == the watermark the last successful run advanced) has no new raw data to
        // score, so a re-score would reproduce IDENTICAL rows; skip the whole pass rather than churn the
        // window. Over a flapping-link offload storm that churn made the reactive Trends/streak reads
        // flicker between full and empty — a scare that looked like data loss (#1196). Scoped via
        // `skipIfUnchanged` to the post-offload caller (refreshAfterCompletedBackfill) ONLY, so an
        // import/edit/settings/recalibrate re-score — which changes scores WITHOUT changing the HR
        // fingerprint — always runs. Twin of the Android WhoopBleClient post-offload `newData` gate.
        if force, skipIfUnchanged, !historical, !wmKey.isEmpty, storedWatermark == wmKey {
            diagnosticSink?("re-score: trigger=post-offload newData=no — skipped (nothing changed since last run)", nil)
            // A completed offload with nothing new in it: the store is as analysed as it can be.
            Self.noteAnalysisCurrent()
            return false
        }
        // Attribute the re-score that is ABOUT TO RUN. `trigger=post-offload` was previously logged only on
        // the SKIP path above, so a post-offload pass that actually RAN was labelled `forced` — in the strap
        // log it was indistinguishable from a settings edit or a recalibrate. #1538 lost three nights to
        // that: every one of the reporter's stalled background passes read `trigger=forced`, which pointed
        // the investigation at the wrong caller entirely. `skipIfUnchanged` is scoped to the post-offload
        // caller ONLY (see the gate directly above), so it is an exact witness for that trigger.
        //
        // A non-forced pass is the AppModel idle tick, which previously emitted NO trigger line at all when
        // it ran — a `re-score: done` with nothing before it. Every completed pass now carries one, so the
        // log can be read by pairing trigger→done instead of by inference.
        //
        // A completed offload / edit / recalibrate always re-scores past the gate above, so an empty or
        // duplicate offload still pays for a full maxDays pass over the whole raw store (#1146).
        // `newData=no` means the fingerprint already equals the watermark the last run advanced: a re-score
        // driven by the trigger, not by data (#1005 background battery). Diagnostic only; the pass runs
        // either way. Twin of the Android WhoopBleClient / AppViewModel attribution.
        let trigger = !force ? "idle" : (skipIfUnchanged ? "post-offload" : "forced")
        let hadNew = wmKey.isEmpty || storedWatermark != wmKey
        diagnosticSink?("re-score: trigger=\(trigger) "
                        + "newData=\(hadNew ? "yes" : "no (nothing changed since last run)")"
                        + (recentOnly ? " recentOnly" : ""), nil)

        // A cold pass: last night first, saved on its own (see `recentFirstDays`). Its days stay in the reuse
        // cache, so the full pass below does not pay for them twice.
        // Also with a warm cache while today has no night yet: that is what is being waited for.
        // A plainly forced pass may follow an edit of last night itself, so for it an equal key proves nothing.
        var leadInDone = !partial && (!force || skipIfUnchanged) && !wmKey.isEmpty && lastNightsKey == wmKey
        let today = Repository.localDayKey(Date())
        let nightMissing = (repo.days.last { $0.day == today }?.totalSleepMin ?? 0) <= 0
        if !partial, !leadInDone, maxDays > Self.recentFirstDays,
           dayScanCache.count <= Self.recentFirstDays || (force && nightMissing) {
            leadInDone = await analyzeRecent(maxDays: Self.recentFirstDays, force: true, recentOnly: true)
        }
        // CHECKED AGAIN: everything above waited, and another caller may have started a pass meanwhile. Two at
        // once did the same work twice and took twice as long.
        guard !computing else { if force && !historical { pendingForcedRescore = true }; return false }

        // #1005: time the whole pass — the trigger line above records WHY; this records how many nights
        // and how long (the CPU cost per run), so a re-score STORM is visible in the strap log.
        let reScoreStart = Date()
        computing = true
        onlyOlderDaysLeft = leadInDone
        if recentOnly, storedWatermark == nil { fullPassOwed = true }
        // #1538: the pass is now past every gate and will do real work. Mark it started durably, so that a
        // process killed mid-pass leaves evidence a LATER process can read — the killed process itself gets
        // no chance to record anything. Cleared beside the watermark at the end; there is no early return
        // between here and there, so "started and never finished" means exactly "killed", never a silent
        // internal skip. `RescoreBackgroundPolicy` reads it to stop re-attempting a pass that cannot
        // finish in the background, which is the livelock in #1538.
        // #1681: keep the token this debt was stamped with. At the end of the pass it is what tells our
        // own debt apart from one a LATER trigger recorded while we were running - the latter must
        // survive us, because the data it was recorded for arrived after we had already read our inputs.
        //
        // This is the SAME discipline the watermark beside it already used and the owed flag did not:
        // capture the value at the start, compare against it at the end, never re-read. `wmKey` is read
        // once at the top and the pass writes back THAT value, so HR arriving mid-pass leaves the
        // watermark behind and the next trigger re-scores. The owed flag was the one piece of per-pass
        // state that skipped the capture and just cleared, which is exactly where #1681 lived. The
        // Kotlin post-offload gate makes the same point in its own words: "captured before the run,
        // written only on success".
        // A historical chunk neither records nor settles the background-rescore debt: it is one slice of a
        // resumable pass, and its short cost would teach `RescoreBackgroundPolicy` the wrong figure.
        let owedToken: String? = partial ? nil : RescoreBackgroundScheduler.markRescoreOwed()
        // #899-A re-arm: clear the lock, then if a forced rescore was dropped while this pass held it,
        // run it ONCE. The flag is cleared BEFORE the re-invoke (a single re-arm), so a forced call landing
        // DURING the re-invoke re-arms it again but a quiet one does not , this can never recurse unbounded.
        // The re-invoke is launched on a fresh `Task` because `defer` is synchronous; by the time it runs
        // `computing` is already false, so its own `guard !computing` passes and it rescores the new data.
        defer {
            computing = false
            onlyOlderDaysLeft = false
            if !partial { fullPassOwed = false }
            // A recent-only pass leaves the request to its caller, which runs the full pass next.
            if pendingForcedRescore, !recentOnly {
                pendingForcedRescore = false
                // Carry THIS pass's window into the re-pass: a heal firing during a wide one-shot pass
                // must re-score the same width, not the default 21 days (Kotlin re-passes with the same
                // maxDays; keep the platforms in lockstep).
                Task { await self.analyzeRecent(maxDays: maxDays, force: true) }
            }
        }

        let up = UserProfile(weightKg: profile.weightKg, heightCm: profile.heightCm,
                             age: Double(profile.age), sex: profile.sex,
                             stepTicksPerStep: profile.stepTicksPerStep)

        let maxHR = profile.hrMaxOverride > 0 ? Double(profile.hrMaxOverride) : nil
        // `asOf` for a historical chunk: every window below is measured from it (see the doc comment).
        let now = asOf ?? Int(Date().timeIntervalSince1970)
        // Device wall-clock offset (seconds east of UTC) for the sleep detector's daytime
        // false-sleep guard (#90): the stager places each window's center on the LOCAL clock
        // so only genuinely-daytime windows face the stricter nap bar. (Computed once; a DST
        // boundary inside the window is a negligible edge case for an hour-of-day band.)
        let tzOffset = TimeZone.current.secondsFromGMT()

        // ── Pass 1: analyse each offloaded night against the IMPORTED-ONLY baseline. For a BLE-only
        // user the imported daily rows are empty, so the HRV baseline isn't usable yet and recovery is
        // null here , but each night's avgHrv/restingHr are computed baseline-INDEPENDENTLY, so we
        // harvest them to SEED the baseline and re-score in pass 2. foldHistory winsorizes outliers.
        //
        // Read the imported rows DIRECTLY (deviceId is the imported id; computed rows live under the
        // sibling `-noop` id) over the full history, sorted chronologically , NOT `repo.days`, which is
        // the merged published cache (it pre-loads prior computed `-noop` rows and back-fills nil
        // imported HRV/RHR/resp fields from computed values). Using the merge contaminated this very
        // "imported-only" baseline with computed values and made the fold window depend on whichever
        // refresh last ran (4000 vs 120 days). This mirrors the Android port's `days(importedDeviceId)`.
        let histRows = (try? await store.dailyMetrics(deviceId: deviceId, from: "0000-01-01", to: "9999-12-31")) ?? []
        // HRV baseline honours the manual "Recalibrate baseline" epoch (noop.hrvBaselineEpoch); the
        // resting-HR baseline honours the Charge-wide sibling (noop.recoveryBaselineEpoch). Pass the
        // per-value "yyyy-MM-dd" day keys (parallel to the values) so foldHistory can drop every night
        // before the epoch. A 0 / absent epoch makes this byte-identical to the plain fold, so scoring is
        // unchanged until the user taps Recalibrate.
        // PERF: the sort and both folds walk the whole history (an epoch adds a date parse per night) and are
        // pure, so they run off the main actor. Both epochs are read HERE, on the main actor, as before; the
        // HRV one passed explicitly is the value its default would have read.
        let hrvEpoch1 = Baselines.hrvBaselineEpoch()
        let recoveryEpoch1 = Baselines.recoveryBaselineEpoch()
        let (hist, hrvBase1, rhrBase1): ([DailyMetric], BaselineState, BaselineState) = await Task.detached(priority: .utility) {
            let ordered = histRows.sorted { $0.day < $1.day }
            let hrv = Baselines.foldHistory(ordered.map { $0.avgHrv }, dayKeys: ordered.map { $0.day }, cfg: hrvCfg,
                                            baselineEpoch: hrvEpoch1)
            let rhr = Baselines.foldHistory(ordered.map { $0.restingHr.map(Double.init) }, dayKeys: ordered.map { $0.day },
                                            cfg: rhrCfg, baselineEpoch: recoveryEpoch1)
            return (ordered, hrv, rhr)
        }.value
        let baselines1 = AnalyticsEngine.ProfileBaselines(hrv: hrvBase1, restingHR: rhrBase1)

        // Keep each night's small result (daily metrics + sessions), NOT the raw streams , every field
        // except recovery is baseline-independent, so pass 2 only re-scores the cheap recovery
        // composite. The hr/rr/resp/gravity arrays go out of scope each iteration (memory stays bounded).
        var scoredNights: [(daily: DailyMetric, strain: Double?, cachedSleep: [CachedSleepSession],
                            workouts: [ExerciseSession], nightlySkin: Double?,
                            sessionMotion: [Int: [Double]],
                            sessionSleepState: [Int: [Int]],
                            hrvDiag: String?,
                            // #1545: carried beside `workouts` because it explains the times that list is
                            // EMPTY, and the emit happens in the main-actor loop below, not here.
                            detectionFunnel: WorkoutDetector.DetectionFunnel?)] = []   // #195: carried from loop 1
        // Nightly values harvested in pass 1, keyed by day, to seed the pass-2 baseline.
        var nightlyHrvByDay: [String: Double?] = [:]
        var nightlyRhrByDay: [String: Double?] = [:]
        // On-device RSA respiration + wear-gated skin-temp means (baseline-independent), harvested to
        // seed resp/skin-temp baselines the same way avgHrv seeds the HRV baseline.
        var nightlyRespByDay: [String: Double?] = [:]
        var nightlySkinByDay: [String: Double?] = [:]

        // Device-registry snapshot for per-day owner resolution (invariant I2 , a day's scores come from
        // exactly ONE source). Read once before the loop: the paired-device list + the active id are
        // stable for the run. With only the seeded 'my-whoop' row paired (the default and every
        // single-WHOOP install) the active strap is `deviceId`, so `resolveDayOwner` below returns
        // `deviceId` for every day and the per-day reads are byte-identical to the pre-I2 behaviour.
        let registry = DeviceRegistryStore(dbQueue: store.registryWriter)
        // #1567: `try?` used to swallow this read, and an empty device list is NOT a neutral outcome —
        // every day then resolves to `.whoop5` (see `skinTempFamily(forOwner:devices:)`), so a WHOOP 4.0's
        // raw skin-temp ADC is read as centidegrees, misses the 28–42 °C worn gate, and the night yields
        // nothing. `regDevices` also supplies the owner's model/brand below, so a failed read degrades more
        // than skin temp alone. Still non-fatal — the pass proceeds on exactly the fallbacks it always did
        // — but it no longer does so in silence. The Kotlin twin reaches this state by a different route (a
        // caller omitting `ownerSource`), hence the different cause token; see `registryUnavailableLine`.
        let regDevices: [PairedDevice]
        do {
            regDevices = try registry.all()
        } catch {
            regDevices = []
            diagnosticSink?(AnalyticsEngine.registryUnavailableLine(importedDeviceId: deviceId), nil)
        }
        let regActiveId = (try? registry.activeDeviceId()) ?? deviceId

        // Floor `now` to LOCAL midnight (#277) so each `dayStart` lands on a local-day boundary and the
        // day keys are LOCAL calendar days, consistent with the dashboard's local "today" lookup. A
        // west-of-UTC user's evening crosses midnight UTC; bucketing by UTC put it in the next UTC day,
        // which the local read never found (Toronto/UTC-4 report).
        //
        // F6: each scanned day now carries its OWN boundaries and UTC offset (`localDayScan`). Stepping back
        // from today's midnight in fixed 86,400 s blocks under today's offset put every day on the far side
        // of a DST transition an hour off its real local midnight (and keyed/filtered it with the wrong
        // offset). On a stretch with no transition the scan is exactly `nowLocalMidnight − k·86400` with
        // `tzOffset` throughout, so nothing moves there. `tzOffset` stays the CURRENT offset for the things
        // that really are "now" (the pass config signature, the habitual-sleep learner).
        let scanDays = Self.localDayScan(now: now, count: maxDays)
        let nowLocalMidnight = scanDays.first.map { Int($0.start.timeIntervalSince1970) }
            ?? Self.midnightLocal(now, offsetSec: tzOffset)
        let oldestScanStart = scanDays.last.map { Int($0.start.timeIntervalSince1970) }
            ?? nowLocalMidnight - (maxDays - 1) * 86_400
        // Where the personal traits are learned from: the normal window, however few days are scored.
        let traitStart = recentOnly ? min(oldestScanStart, nowLocalMidnight - 20 * 86_400) : oldestScanStart

        // ── Learned habitual midsleep (#547) ──────────────────────────────────
        // Compute the user's habitual midsleep ONCE per run from the trailing sleep history so the
        // main-night scored pick aligns to their REAL bedtime (a late/shift sleeper), not a fixed clock
        // band. Read the stored sleep sessions (imported WHOOP-export + computed "-noop") over the
        // analysis window, make one HistoryBlock per session keyed by the LOCAL calendar day of its
        // midpoint, and let the learner pick the longest block per day (so naps drop out automatically).
        // Returns nil under `habitualMinDays` of history → cold-start: every `analyzeDay`/`sleepEditedDaily`
        // call below stays on the overnight-band bonus. The same value threads into both seams so analytics
        // and the Sleep tab resolve to the identical block. (#547)
        let (habitualMidsleepSec, nightlyHours) = await Self.computeHabitualSleep(
            store: store, importedId: deviceId, computedId: deviceId + "-noop",
            windowStart: traitStart - 86_400 - StreamReadCap.lookbackSeconds,
            windowEnd: now, offsetSec: tzOffset)
        // Wave 0 (SL1/T1): personal sleep REGULARITY + population-anchored NEED, computed ONCE from the
        // trailing per-night durations and threaded to every analyzeDay below (mirrors the midsleep
        // learner just above — one personal trait per run, applied to the whole re-scored history so
        // Rest stops running on a flat neutral-0.5 consistency and a fixed 8 h need). Recent 28-night
        // window for regularity (a recent-behaviour signal); full history for the need's upper-quartile
        // "unrestricted nights" estimate. Both degrade honestly on thin history (consistency → nil →
        // neutral term; need → population default), so cold-start is unchanged.
        // Nightly-metrics rework (O1): the wearer's personal overnight HR level for the sleep-detection HR gate
        // and the onset/wake trim. PER NIGHT, AS OF THAT NIGHT (review S4): it used to be ONE value per pass,
        // taken over "now − 30 d", so the full-history rescore applied today's level to every night back to the
        // first, and it sat in the pass-global cache signature where any 0.5 bpm drift dropped the whole cache.
        // Now the banked nights are read ONCE here and each scored day takes the baseline of the nights that
        // ended BEFORE it (`asOfSleepHRBaseline`), rounded to 1 bpm, and that value joins the day's OWN cache
        // key. nil on cold start (the day-median gate alone, as before).
        let sleepHRNights = await Self.bankedSleepHRNights(
            store: store, importedId: deviceId, computedId: deviceId + "-noop",
            windowStart: traitStart - StreamReadCap.lookbackSeconds - Self.sleepHRBaselineHorizonS,
            windowEnd: now, limit: max(400, (max(maxDays, 21) + 31) * 6))
        let sleepConsistency = VitalityEngine.sleepConsistency(nightlyHours: Array(nightlyHours.suffix(28)))
        let sleepNeedHours = AnalyticsEngine.Rest.personalizedNeedHours(nightlyHours: nightlyHours,
                                                                        age: profile.age)
        // F4: record the pair so every Rest reader outside this pass (the display recomputes, the
        // sleep-debt need) resolves through the SAME need/regularity the pass scores Rest and Charge with.
        // Not from a HISTORICAL chunk: those are the need/regularity of years ago, not of the nights now.
        if !historical {
            AnalyticsEngine.Rest.recordEngineInputs(needHours: sleepNeedHours, consistency: sleepConsistency)
        }

        // ── FIX 1 (main-actor jank): run the ENTIRE per-day enumeration OFF the main actor ───────────
        // Every `await store.…` read inside this loop has its continuation RESUME on the main actor
        // (the engine is `@MainActor`), so on a fresh-import 4000-day pass the ~32 000 read-resumes
        // monopolise the main actor for ~1 minute and SwiftUI can't render. The per-day reads + scoring
        // touch NO `@Published`/`repo`/`profile` state , only the captured immutable inputs, the
        // `WhoopStore` actor, the nonisolated `registry`, and the pure `resolveDayOwner` /
        // `bandSleepStateSamples` / `AnalyticsEngine.analyzeDay`. So we hoist the whole loop into ONE
        // `Task.detached(priority:.utility)` whose continuations resume OFF the main actor, then hop back
        // here only to fold the results into `@Published`-feeding state and `refresh()` once at the end.
        // The per-day SCORING ORDER, the `hr.count >= 200` skip, and the maxDays semantics are unchanged;
        // only the executor the reads resume on changes. Diagnostic (#691) lines are computed inside (pure
        // inputs) and returned so they can be replayed through `diagnosticSink` here, in the SAME order.
        let computedId = deviceId + "-noop"
        // Bind `deviceId` (a MainActor instance `let`) to a local Sendable `String` so the @Sendable
        // detached closure captures the VALUE, never `self` (which would be an isolation violation).
        let ownerFallbackId = deviceId
        // Sleep & Rest test mode (E5): read the zero-cost gate ONCE here (a single Bool) and capture it
        // into the detached loop. When false (the default), no per-day trace sink is built and analyzeDay
        // runs its byte-identical default path. When true, each day collects its gate-trace + Rest line,
        // replayed below through `diagnosticSink` tagged `.sleep` in per-day order.
        let sleepTraceActive = TestCentre.active(.sleep)
        // HRV & Autonomic test mode (#141): read the zero-cost gate ONCE. When true, each day collects the
        // nightly per-window RMSSD (by stage) + the whole-night/deep-only/last-SWS summary, replayed below
        // tagged `.hrv`. When false (the default), no HRV trace is built and analyzeDay's path is unchanged.
        let hrvTraceActive = TestCentre.active(.hrv)
        // HRV window (#141): read ONCE. When the user picked WHOOP-style, the nightly HRV is RMSSD over deep
        // sleep only; default whole-night otherwise. Captured into the detached loop, threaded to analyzeDay.
        let deepHrvWindow = UserDefaults.standard.string(forKey: UnitPrefs.hrvWindowKey) == HrvWindow.deep.rawValue
        // Steps test mode: read the zero-cost gate ONCE here (a single Bool) and capture it into the detached
        // loop. When false (the default), no raw-counter trace is built per day. When true, each day collects
        // the 5/MG cumulative @57 series + wrap-aware deltas + dropped deltas, replayed below tagged `.steps`.
        // The trace recomputes the SAME wrap-aware sum analyzeDay already did, so the steps total is unchanged.
        let stepsTraceActive = TestCentre.active(.steps)
        // #103/queue-11a: read the SpO₂ candidate display toggle ONCE here (off the detached executor,
        // matching the other toggle reads above). When ON, each night's candidate mean (WHOOP:
        // `spo2_candidate_82`; Oura: ceiling@100 `0x6F`, see the per-day block below) is written to
        // metricSeries as "spo2_candidate" under the "-noop" device ID, so the Blood Oxygen tile can
        // surface it as a "strap estimate (unverified)" fallback. Default OFF per the derived-biosignal
        // rule (CLAUDE.md) — neither candidate is a validated calibration.
        let spo2CandidateDisplayOn = PuffinExperiment.spo2CandidateDisplayEnabled
        // #1545: the Effort TRIMP recipe, read ONCE per pass. Global (same for every day), so it folds
        // into the config signature below rather than the per-day key.
        let effortMethodGlobal = PuffinExperiment.effortMethod
        let dayCycleMode = DayCycleMode.persisted(UserDefaults.standard.string(forKey: DayCycleMode.storageKey))

        // Real (non-detected) workouts in the scored window — manual / re-labelled / imported rows under the
        // strap source plus Health imports. Read HERE, before the scan loop, for two readers: the de-duplication
        // of detected bouts after it (see below), and the day Effort's zone-1 gate inside it — every minute of
        // a known workout counts as MOVING (`AnalyticsEngine.analyzeDay(knownWorkoutWindows:)`), so a stationary
        // bike or rowing session the wrist barely registers pays zone 1 in the day total as it does in the bout.
        let windowStart = now - maxDays * 86_400 - StreamReadCap.lookbackSeconds
        var realWorkouts = (try? await store.workouts(deviceId: deviceId, from: windowStart,
                                                       to: now, limit: 100_000)) ?? []
        realWorkouts += (try? await store.workouts(deviceId: "apple-health", from: windowStart,
                                                    to: now, limit: 100_000)) ?? []
        // CORRECTED NIGHTS GO THROUGH THE SAME SCORING AS DETECTED ONES. A correction used to replace only the
        // sleep length and the stages afterwards; HRV, resting HR, breathing and with them Charge stayed those of
        // whatever had been detected. Healed first, so this pass already scores the stages of late data.
        let healedEdits = await repo.selfHealEditedStages(from: windowStart, to: now)
        var correctedByDay: [String: (key: String, sessions: [SleepSession], isNight: Bool)] = [:]
        for (editDay, rows) in Dictionary(grouping: healedEdits, by: {
            AnalyticsEngine.dayString($0.endTs, offsetSec: tzOffset)
        }) {
            let ordered = rows.sorted { $0.startTs < $1.startTs }
            let sessions = ordered.compactMap { AnalyticsEngine.sleepSession(fromCorrected: $0) }
            guard !sessions.isEmpty else { continue }
            let key = ordered.map { "\($0.effectiveStartTs)-\($0.endTs)-\(($0.stagesJSON ?? "").hashValue)" }
                .joined(separator: ",")
            // A nap added by hand says nothing about the night, which may still have to be found.
            let isNight = ordered.contains { $0.startTsAdjusted != nil || $0.endTs - $0.startTs >= 3 * 3_600 }
            correctedByDay[editDay] = (key: key, sessions: sessions, isNight: isNight)
        }
        let correctedSleep = correctedByDay
        // Plain Int pairs, so the detached loop captures Sendable values only.
        let knownWorkoutWindows: [(start: Int, end: Int)] = realWorkouts.map { (start: $0.startTs, end: $0.endTs) }

        // Zero the per-day probe counters so the line emitted after the steps phase describes THIS pass
        // and never accumulates across the back-to-back passes an offload storm is made of. Must precede
        // the day loop below, which is the scoring half of the owner probes. See `StoreProbeTally`.
        _ = StoreProbeRecorder.take()
        // ── #1005 BATTERY: per-day reuse cache setup (see `dayScanCache`) ────────────────────────────
        // The stager toggles are read per-day inside the loop below, but they are global (same value every
        // day); read them ONCE here too so the config signature can fold them without reaching into the
        // detached loop.
        let useSleepStagerV2Global = PuffinExperiment.experimentalSleepV2Enabled
        let useMotionAwareWakeGlobal = PuffinExperiment.motionAwareWakeEnabled
        // Cache eligibility for the whole pass: never reuse while a Test-Centre trace is active (a cached
        // scan carries no fresh gate trace). Owner-level eligibility (registered WHOOP) is checked per day.
        // #1575: an active trace no longer disables reuse. Swift was already safe by construction here —
        // `DayScan` carries `sleepTrace` / `hrvTrace` / `stepsTrace`, a cache hit appends the whole scan, and
        // the main-actor loop replays all three — so the gate was the only thing costing a full 21-day
        // re-read + re-score on every pass whenever a diagnostic was switched on. (Kotlin emits its trace
        // inline in pass 1 and therefore needed per-day recorders to reach the same place.)
        // A historical chunk neither reads nor feeds the reuse cache: its days are not the window the
        // steady-state passes reuse, and pruning the cache to them would throw the recent days away.
        let dayCacheEligible = !historical
        // The pass config signature — every input that feeds `analyzeDay` but is NOT in the per-day key, so
        // a change to any of them must invalidate every cached night. baselines1 is signed structurally
        // (any BaselineState field change ⇒ a different string); Doubles by raw bit-pattern (exact, locale-
        // free). Only ever compared to itself in memory, so cross-platform string identity isn't required.
        //
        // These are NOT all "stable across an offload storm", as this comment claimed until #1538 went
        // looking. #1402 already had to fix `baselines1` for exactly that wrong assumption, and three more
        // fields have the same shape: `sleepNeedHours`, `sleepConsistency` and `habitualMidsleepSec` all
        // come out of `computeHabitualSleep(windowEnd: now)`, which reads the computed `-noop` sleep
        // sessions THE PREVIOUS PASS BANKED — a feedback loop from this pass's own output. Any night whose
        // banked session moves changes them: `sleepConsistency` is 1−CV over 28 nights and
        // `habitualMidsleepSec` a circular mean, so both shift with ANY night, while `sleepNeedHours` is a
        // 75th percentile and usually does not.
        //
        // But that is CORRECT invalidation, not churn to be quantized away — a night going from
        // half-loaded to complete really does change what every day should be scored against, and the
        // swings are large rather than drift, so no tolerance both preserves scores and stops the drop.
        // What keeps it affordable is that the post-backfill re-score is COALESCED on both platforms: iOS
        // debounces `lastSyncedAt` by 2 s (#755), Android gates on `analyzeAfterBackfillScheduled` plus a
        // trailing delay. So this fires once per completed backfill, not once per chunk. That coalescing is
        // load-bearing for the cache — removing it would reintroduce the #1402 storm in a form no signature
        // change can fix.
        // Field names live in `dayCacheConfigFields`, in this exact order. Kept there rather than here so
        // the construction stays a plain value list. Add or reorder here and add or reorder there:
        // `changedConfigField` refuses to name anything when the counts disagree, but it cannot see a
        // REORDER, which would quietly label the wrong field.
        // Type-checker relief (CI: "unable to type-check this expression in reasonable time"): every
        // optional-with-fallback and closure-based element is resolved into an explicitly typed `String`
        // first, so the literal below is a plain `[String]` of names. Same values, same order.
        let sigHrv: String = String(describing: baselines1.hrv)
        let sigRhr: String = String(describing: baselines1.restingHR)
        let sigAge: String = String(up.age.bitPattern)
        let sigTicks: String = String(up.stepTicksPerStep.bitPattern)
        let sigMaxHR: String = maxHR.map { (v: Double) -> String in String(v.bitPattern) } ?? "nil"
        let sigTz: String = "\(tzOffset)"
        let sigNeed: String = String(sleepNeedHours.bitPattern)
        let sigConsistency: String = sleepConsistency.map { (v: Double) -> String in String(v.bitPattern) } ?? "nil"
        let sigMidsleep: String = habitualMidsleepSec.map { (v: Int) -> String in String(v) } ?? "nil"
        let sigV2: String = "\(useSleepStagerV2Global)"
        let sigMotionWake: String = "\(useMotionAwareWakeGlobal)"
        let sigDeep: String = "\(deepHrvWindow)"
        let sigSpo2: String = "\(spo2CandidateDisplayOn)"
        let sigEffort: String = "\(effortMethodGlobal)"
        let sigCycle: String = dayCycleMode.rawValue
        let dayCacheConfigFieldsList: [String] = [
            sigHrv,
            sigRhr,
            sigAge, up.sex, sigTicks,
            sigMaxHR,
            sigTz,
            sigNeed,
            sigConsistency,
            sigMidsleep,
            sigV2, sigMotionWake, sigDeep,
            sigSpo2,
            // #1545: MUST be here. The Effort recipe changes every day's strain, so a cached scan
            // produced under one method is stale the moment the user switches — serving it would show a
            // window of days scored by a recipe the user just turned off, with nothing to explain it.
            sigEffort,
            sigCycle,
            // (The personal sleep-HR baseline is NOT here since review S4: it is per night and rides each
            // day's own key — see `asOfSleepHRBaseline`.)
        ]
        let dayCacheConfigSig: String = dayCacheConfigFieldsList.joined(separator: "|")
        // Drop the whole cache on a config change, then snapshot it into a Sendable `let` for the detached
        // loop (the engine is @MainActor; the loop can't touch `self`). The loop returns the updated cache
        // and we write it back after `.value`.
        // #2073: recorded, because a dropped cache leaves no entry to compare and the miss tally would
        // otherwise stay silent on the very case it exists to explain.
        var dayCacheConfigDropped = false
        var dayCacheConfigMoved = ""
        // (A historical chunk does not use the cache, so it neither drops it nor moves its signature.)
        if !historical, dayCacheConfigSig != dayScanCacheConfigSig {
            dayCacheConfigMoved = Self.changedConfigField(previous: dayScanCacheConfigSig,
                                                          current: dayCacheConfigSig)
            dayScanCache.removeAll()
            dayScanCacheConfigSig = dayCacheConfigSig
            dayCacheConfigDropped = true
        }
        let inDayScanCache = dayScanCache

        let (scanned, skippedDayLines, updatedDayScanCache):
            ([DayScan], [String], [String: (key: String, scan: DayScan)]) = await Task.detached(priority: .utility) {
            var out: [DayScan] = []
            // Days skipped below (too few HR samples) never get a DayScan, so this diagnostic can't ride
            // along on one; carried out alongside `out` and replayed through `diagnosticSink` on the main
            // actor below, same as `rhrLine`/the trace arrays. Mirrors the Kotlin `diag` sink.
            var skippedDayLines: [String] = []
            // #1121: days skipped for too little raw HR, collected and emitted as ONE line after the loop
            // instead of one line each, every pass — see `skippedSleepDaysLine`. A LOCAL here, where the
            // Kotlin twin has to use a field: its `analyzeRecentOnCpu` is `suspend` and sits against the JVM
            // method-size ceiling, so an extra local live across the loop costs a save/restore at every
            // suspension point. No such constraint applies here, and the emitted line is identical either
            // way — do not "align" the two shapes.
            var skippedSleepDays: [(day: String, hrSamples: Int)] = []
            // #938: the WHOOP 4.0 ADC offset is per-device, not per-night. Learn one anchor per owner
            // from the whole scan window and reuse it for every night so cross-night deviations survive.
            let skinAnchorScanFrom = traitStart - StreamReadCap.lookbackSeconds
            let skinAnchorScanTo = nowLocalMidnight + 18 * 3_600
            var skinAnchorByOwner: [String: Double] = [:]
            var skinAnchorResolvedOwners = Set<String>()
            // #1005: the reuse cache, snapshotted in from the main-actor stored property; mutated here and
            // returned so it can be written back after `.value`. `dayCacheReused` counts hits for a one-line
            // diagnostic carried on `skippedDayLines`.
            var dayScanCacheLocal = inDayScanCache
            var dayCacheReused = 0
            // #2073: WHY a night missed, tallied by cause. The reuse count alone cannot separate "today's
            // heart rate grew" from "something shared by all 21 keys moved", and those need different fixes.
            var dayCacheMissBy: [String: Int] = [:]
            // #2073: a cache dropped wholesale leaves NO entry to compare, so without this the tally would
            // stay silent and the line would read reused=0/21 with nothing saying why.
            if dayCacheConfigDropped { dayCacheMissBy["configDropped(\(dayCacheConfigMoved))"] = 1 }
            // #1538: per-phase cost tally. `prep` brackets the nine windowed store reads plus the
            // session matching that sits between them and `analyzeDay`; `score` brackets `analyzeDay`
            // itself. Emitted once per pass beside the reuse line.
            var dayPrepSeconds = 0.0
            var dayScoreSeconds = 0.0
            // #1538: days that were actually cacheable this pass (freshly scored AND stored under a key).
            // Together with `dayCacheReused` this is the honest denominator for the reuse ratio — see the
            // diagnostic at the end of the loop.
            var dayCacheCacheable = 0
            // #1538: backward sliding read buffers for the two heavy streams. Pass 1 walks backwards over
            // 54-hour windows on a 24-hour stride, so consecutive days overlap by 30 hours and every row
            // was being materialised ~2.25x per pass. These read the missing stride only; every case the
            // planner cannot prove safe falls back to exactly the read that shipped before them. HR and
            // R-R only: the other eight streams are thousands of rows against these two's tens of
            // thousands, so this is nearly all of the win for two call sites of blast radius.
            // Each window's read cap and its truncation threshold must be the SAME number: the window
            // declines to slice a read that came back at the cap, because `ORDER BY ts ASC LIMIT` drops the
            // NEWEST rows. Were the two to drift apart, a truncated read would stop being recognised and the
            // buffer would be sliced while missing its tail — wrong scoring inputs, silently. Passing one
            // `StreamReadCap` value into both slots below keeps that guarantee per stream.
            //
            // #1538: the two streams no longer share ONE cap. 200,000 was sized for HR (a full 54h window is
            // ~194,400 rows, 3% under) and silently truncated R-R, which is per-BEAT and runs to 233k-389k
            // over the same window. A field capture showed `rr[... truncated=10]` — ten nights scored on R-R
            // missing its tail. See `StreamReadCap` for the arithmetic.
            let hrWindow = SlidingStreamWindow<HRSample>(tsOf: { $0.ts }, limit: StreamReadCap.hr) { o, f, t in
                try? await store.hrSamples(deviceId: o, from: f, to: t, limit: StreamReadCap.hr)
            }
            let activeWhoop5RR = (try? await store.isWhoop5RRSource(deviceId: regActiveId)) ?? true
            let rrWindow = SlidingStreamWindow<RRInterval>(tsOf: { $0.ts }, limit: StreamReadCap.rr) { o, f, t in
                try? await store.rrIntervals(deviceId: o, from: f, to: t, limit: StreamReadCap.rr,
                                            unlabelledAliasOfWhoop5: activeWhoop5RR && o == Repository.whoopSource)
            }
            for dayWindow in scanDays {
                // F6: this day's own local midnight, the next day's, and the UTC offset in effect at its
                // start — not today's offset stepped back in fixed 24 h blocks.
                let dayStart = Int(dayWindow.start.timeIntervalSince1970)
                let nextDayStart = Int(dayWindow.nextStart.timeIntervalSince1970)
                let dayOffset = dayWindow.utcOffsetSeconds
                let day = AnalyticsEngine.dayString(dayStart, offsetSec: dayOffset)
                // S4: this night's personal sleep-HR baseline, from the banked nights that ended before its
                // day began (already rounded to 1 bpm, so it is stable enough to key the day cache on).
                let sleepHRBaseline = Self.asOfSleepHRBaseline(sleepHRNights, before: dayStart)
                let sleepHRKey: String = sleepHRBaseline.map { (v: Double) -> String in String(Int(v)) } ?? "nil"
                // The known workouts touching this calendar day, for the day Effort's zone-1 gate. They KEY the
                // night too (below): a manual workout logged after the day was scored changes its Effort
                // without moving its heart rate.
                let dayKnownWorkouts = knownWorkoutWindows.filter { $0.start < nextDayStart && $0.end >= dayStart }
                let knownWorkoutsKey = dayKnownWorkouts.map { "\($0.start)-\($0.end)" }.joined(separator: ",")
                // Read a generous window around the night that ends on `day`; the stager finds the span.
                let from = dayStart - StreamReadCap.lookbackSeconds
                // Sleep read-window END — see `sleepReadWindowEnd`.
                let to = Self.sleepReadWindowEnd(dayStart: dayStart,
                                                 nowLocalMidnight: nowLocalMidnight,
                                                 now: now, nextDayStart: nextDayStart)

                // I2: pick the single device that owns this day, and read ITS streams below. With one device
                // this resolves to `deviceId` (active strap, has data → priority 0), so nothing changes; with
                // multiple sources the day is scored from exactly one (active strap > other live straps >
                // imports, or a locked override). Falls back to `deviceId` if the registry is unreadable.
                let dayOwner = await Self.resolveDayOwner(day: day, from: from, to: to, store: store,
                                                          devices: regDevices, activeId: regActiveId,
                                                          registry: registry, fallbackDeviceId: ownerFallbackId)
                let owner = await Self.nightOwner(day: day, dayOwner: dayOwner, dayStart: dayStart, store: store,
                                                  devices: regDevices, registry: registry)

                // ── #1005 BATTERY: per-day reuse (see `dayScanCache`) ───────────────────────────────
                // Reuse this night's already-scored `DayScan` when its scored inputs are provably unchanged
                // since we last scored it THIS session, skipping the 7 stream reads + `analyzeDay`. Gated to a
                // registered WHOOP owner (4.0 or 5/MG) via the UN-coalesced `forRegistryDevice` — which
                // returns nil for a ring/import/unknown, so the cache never treats one as a WHOOP (a ring's
                // `providedSleep` could change a day without an HR move; a WHOOP normally streams gravity, so
                // its `providedSleep` is empty and the reuse is byte-identical — and since #1801 a WHOOP with
                // NO gravity gets an HR-only `providedSleep` instead, which is derived from the very HR the
                // key already fingerprints, so the reuse stays sound by a different route). The per-day key folds the
                // night's HR fingerprint (a narrower per-day witness than the whole-pass raw-input gate) and, for a
                // 4.0, the window-wide skin anchor (a re-anchor from another night shifts that night's skin
                // conversion without moving its HR). A 5/MG banks skin-temp centidegrees directly — no
                // per-device raw anchor — so its anchor slot stays nil. Pass-global inputs (profile/
                // baselines1/toggles) already dropped the whole cache above on change. A miss falls straight
                // through to the identical full path.
                var dayCacheKey: String? = nil
                if dayCacheEligible,
                   let ownerFamily = DeviceFamily.forRegistryDevice(
                        model: regDevices.first(where: { $0.id == owner })?.model,
                        brand: regDevices.first(where: { $0.id == owner })?.brand) {
                    // Resolve the 4.0 window-wide anchor BEFORE the gate (it's a key input); once per owner,
                    // reads the sparse skin stream — not the big HR one. This pre-populates `skinAnchorByOwner`,
                    // so the existing per-day anchor block below sees the owner already resolved and is a
                    // no-op — byte-identical anchor either way. Skipped for a 5/MG (anchor stays nil).
                    if ownerFamily == .whoop4, !skinAnchorResolvedOwners.contains(owner) {
                        let windowSkin = (try? await store.skinTempSamples(deviceId: owner,
                                                                           from: skinAnchorScanFrom,
                                                                           to: skinAnchorScanTo,
                                                                           limit: StreamReadCap.skin)) ?? []
                        if let anchor = Whoop4SkinTemp.deviceAnchorRaw(windowSkin.map { $0.raw }) {
                            skinAnchorByOwner[owner] = anchor
                        }
                        skinAnchorResolvedOwners.insert(owner)
                    }
                    if let fp = try? await store.hrFingerprint(deviceId: owner, from: from, to: to),
                       let streamFp = try? await store.dayStreamFingerprint(deviceId: owner, from: from, to: to) {
                        let key = AnalyzeRecentDayCache.cacheKey(
                            owner: owner, hrCount: fp.count, hrMaxTs: fp.maxTs,
                            skinAnchorRaw: skinAnchorByOwner[owner],
                            // #29: the OTHER scored streams for this night. Without it a night whose R-R
                            // (or resp/SpO2) landed after its HR keys identically to the HR-only scan it
                            // was scored from, and the HRV-less result is re-served for the rest of the
                            // session — force refresh included, since `force` only bypasses the whole-pass
                            // watermark gate above, never this one. Both reads are index-only aggregates
                            // over the same `(deviceId, ts)` keys; a miss costs the 7 full stream reads
                            // this gate exists to skip.
                            // S4: the night's as-of personal sleep-HR baseline (1 bpm) steers detection, so it
                            // keys the night. Placed BEFORE `rrAlias5=` so `missReason` reads it as "streams".
                            streams: streamFp
                                + "|sleepHR=" + sleepHRKey
                                + "|workouts=" + knownWorkoutsKey
                                + "|edits=" + (correctedSleep[day]?.key ?? "")
                                + "|rrAlias5=\(activeWhoop5RR && owner == Repository.whoopSource)",
                            // #1575: `hrvTraceActive &&` matters. With the HRV trace OFF no detail
                            // line is ever produced, so the flag describes nothing — but it would still
                            // flip at midnight and invalidate yesterday, charging EVERY user an extra
                            // day's re-score to protect lines they never see. Gating it keeps the default
                            // path exactly as it was.
                            hrvWindowDetail: hrvTraceActive && dayStart == nowLocalMidnight)
                        dayCacheKey = key
                        if dayScanCacheLocal[day] == nil {
                            // No entry at all: a first pass, a night new to the window, or a cache just
                            // dropped wholesale. Counted so a total miss always carries a cause.
                            dayCacheMissBy["absent", default: 0] += 1
                        }
                        if let cached = dayScanCacheLocal[day] {
                            if cached.key == key {
                                out.append(cached.scan)
                                dayCacheReused += 1
                                continue
                            }
                            let why = AnalyzeRecentDayCache.missReason(cachedKey: cached.key, freshKey: key)
                            dayCacheMissBy[why, default: 0] += 1
                        }
                    }
                }

                // #1538: split the per-day cost into the READ+PREP phase and the SCORE phase. The pass has
                // only ever timed itself end to end, so whether ~22.6 s per night is spent materialising
                // ~2.25 windows' worth of rows or inside `analyzeDay` is unmeasured — and that split is
                // what decides whether narrowing the read windows is worth building at all. Measured, not
                // guessed, for the same reason the day-cache duration is.
                let tPrep0 = Date()
                let hr = await hrWindow.rows(owner: owner, from: from, to: to)
                guard hr.count >= IntelligenceEngine.minHrSamples else {
                    // This day still paid for its read; count it, or the tally under-reports exactly the
                    // sparse-history installs where reads dominate most.
                    dayPrepSeconds += Date().timeIntervalSince(tPrep0)
                    skippedSleepDays.append((day: day, hrSamples: hr.count))
                    if dayStart == nowLocalMidnight,
                       let window = Self.nightCoverageWindow(dayStart: dayStart, now: now) {
                        NightEvidence.measure(day: day, hr: hr, rr: [], gravity: [], window: window).save()
                    }
                    continue
                }
                let strictWhoop5RR = (try? await store.isWhoop5RRSource(deviceId: owner,
                    unlabelledAliasOfWhoop5: activeWhoop5RR && owner == Repository.whoopSource)) ?? true
                let rr = await rrWindow.rows(owner: owner, from: from, to: to, allowReuse: !strictWhoop5RR)
                // `forScoring` drops an Oura ring's respiration rows: those are the ring's OWN per-window
                // RATE (0x6A, milli-bpm, ~1 row per 5 min), stored as instrumentation, while the stager
                // reads this stream as a ~1 Hz raw ADC waveform. Refusing by provenance keeps the
                // instrumentation out of every scored path by construction rather than by cadence luck.
                // A WHOOP owner is unaffected, and this day scores exactly as it did before those rows
                // existed. See `OuraRespScale.forScoring`.
                // ONE read, TWO consumers, and they must not be confused for each other. `forScoring`
                // strips an Oura ring's rows from the STAGER's input: the stager reads this stream as a
                // ~1 Hz raw ADC waveform and peak-detects it, and the ring's rows are a per-window RATE —
                // the wrong shape, however good the rate. `forVendorRate` hands those same rows to
                // `analyzeDay` as what they are: the device's OWN measured respiratory rate, which
                // becomes the night's `respRateBpm` instead of the RSA estimate. A WHOOP owner gets the
                // rows in the first list and nothing in the second, so its night is unchanged.
                let respRows = (try? await store.respSamples(deviceId: owner, from: from, to: to,
                                                             limit: 200_000)) ?? []
                let resp = OuraRespScale.forScoring(respRows, deviceId: owner)
                let vendorResp = OuraRespScale.forVendorRate(respRows, deviceId: owner)
                let grav = (try? await store.gravitySamples(deviceId: owner, from: from, to: to,
                                                            limit: StreamReadCap.gravity)) ?? []
                let steps = (try? await store.stepSamples(deviceId: owner, from: from, to: to, limit: 200_000)) ?? []
                let skin = (try? await store.skinTempSamples(deviceId: owner, from: from, to: to, limit: StreamReadCap.skin)) ?? []
                // #93: WHOOP 4.0 raw SpO2 PPG samples for the night; analyzeDay banks the nightly red/IR ADC
                // means on the DailyMetric. Empty on a 5/MG (no v24 spo2 channels) → the raw means stay nil.
                let spo2 = (try? await store.spo2Samples(deviceId: owner, from: from, to: to, limit: 200_000)) ?? []
                // #938: the strap family that WROTE this owner's skin-temp rows, so analyzeDay converts the raw
                // register on the right scale (5/MG banks centidegrees, a WHOOP 4.0 v24 banks a raw ADC). The
                // registry knows each device's model; unknown/non-WHOOP owners fall back to `.whoop5` (the prior
                // /100 behaviour), so this only changes the mapping for a device positively identified as a 4.0.
                let skinFamily = Self.skinTempFamily(forOwner: owner, devices: regDevices)
                // #1467: the worn-gate timestamp tolerance for this owner (0 for WHOOP, byte-identical).
                let skinWornToleranceSec = Self.skinTempWornToleranceSec(forOwner: owner, devices: regDevices)
                // #938 (second capture): learn THIS device's worn skin-temp anchor raw ONCE, WINDOW-WIDE (the
                // whole scan window's skin samples), not per-night. The @72 skin-temp ADC's register offset is
                // per-device — a second real 4.0 strap shares the no-contact floor (~509) + 11-bit saturation
                // (2047) but a worn band ~1100–1600 (nightly mean raw ~1290), which the global 826 anchor maps
                // to 47–72 °C, so 100% of its worn samples fail the 28–42 °C gate (kept=0, no baseline, no
                // signal). WINDOW-WIDE, not per-night: a per-night re-centre would subtract each night's own
                // mean and ERASE the cross-night deviation the skinTempDevC signal exists to carry.
                // Deterministic per run; SAFE because the skin baseline is re-folded from the SAME window's
                // nightly means every run, so this constant offset cancels in the deviation. nil for a non-4.0
                // owner (`.whoop5` ignores the anchor) or when <100 in-band samples exist → the conversion
                // falls back to the global anchor (byte-identical to today).
                let skinAnchorRaw: Double?
                if skinFamily == .whoop4 {
                    if !skinAnchorResolvedOwners.contains(owner) {
                        let windowSkin = (try? await store.skinTempSamples(deviceId: owner,
                                                                           from: skinAnchorScanFrom,
                                                                           to: skinAnchorScanTo,
                                                                           limit: StreamReadCap.skin)) ?? []
                        if let anchor = Whoop4SkinTemp.deviceAnchorRaw(windowSkin.map { $0.raw }) {
                            skinAnchorByOwner[owner] = anchor
                        }
                        skinAnchorResolvedOwners.insert(owner)
                    }
                    skinAnchorRaw = skinAnchorByOwner[owner]
                } else {
                    skinAnchorRaw = nil
                }
                // Wrist-wear events in the night window, paired into off-wrist [start, end) intervals for the
                // off-wrist sleep backstop (#500). The HR-gap proxy in the stager is the always-on guard;
                // these explicit intervals sharpen it under the FRACTIONAL rule (#504) , a session is dropped
                // only when its off-wrist coverage reaches maxOffWristSleepFraction, so a real night with a
                // short off-wrist tail survives. Pairing needs WRIST_ON too (to bound each interval); a span
                // still open at the window end closes at `to`. Empty when the strap emitted no wrist events.
                let wristEvents = (try? await store.events(deviceId: owner, from: from, to: to, limit: 50_000)) ?? []
                let wristOff = AnalyticsEngine.offWristIntervals(events: wristEvents, windowEnd: to, hr: hr)

                // Calendar-day window for the ADDITIVE daily totals (steps + calories). The night window
                // above is anchored to the current time-of-day and ends at dayStart+12h, so for a PAST
                // day whose late hours sit after that bound those hours are never read and the totals
                // undercount. Read exactly [localMidnight(day), localMidnight(day)+86400) and hand it to
                // analyzeDay's dayHr/daySteps, which use it ONLY for those totals. `dayStart` is already a
                // LOCAL midnight (the store range is inclusive, so end at -1 s). (#277 , local-day
                // bucketing.) F6: the day ends at the NEXT day's own start — 23 or 25 h on a DST day.
                let dayMid = dayStart
                let dayEnd = nextDayStart - 1
                // Same `owner` as the night window above (I2): the additive day totals must come from the
                // one device that owns the day, never a mix.
                // #997 (ryanbr): for a PAST day (20 of 21 in the default scan) the night window above reads
                // through to nextMidnight, so the calendar day [dayMid, dayEnd] is a strict subset of the
                // hr/steps/grav lists already in memory — derive the day streams by filtering them
                // (AnalyticsEngine.daySliceFromNight) instead of a second store read (~60 redundant reads
                // per pass, incl. the big HR ones). TODAY (its day runs past the 18 h night cap) and a
                // night read that hit the 200_000 limit DECLINE (nil) and read directly, so the shortcut
                // can only ever skip work, never change data. Byte-identical: same owner, same inclusive
                // bounds, same ts-ASC order as the direct read. (`??` can't take an `await` right-hand
                // side, hence the explicit if/else at each site.)
                let dayHr: [HRSample]
                if let slice = AnalyticsEngine.daySliceFromNight(hr, nightLo: from, nightHi: to,
                                                                 dayLo: dayMid, dayHi: dayEnd, ts: { $0.ts }) {
                    dayHr = slice
                } else {
                    dayHr = (try? await store.hrSamples(deviceId: owner, from: dayMid, to: dayEnd, limit: 200_000)) ?? []
                }
                let daySteps: [StepSample]
                if let slice = AnalyticsEngine.daySliceFromNight(steps, nightLo: from, nightHi: to,
                                                                 dayLo: dayMid, dayHi: dayEnd, ts: { $0.ts }) {
                    daySteps = slice
                } else {
                    daySteps = (try? await store.stepSamples(deviceId: owner, from: dayMid, to: dayEnd, limit: 200_000)) ?? []
                }
                // Full calendar-day gravity for WORKOUT detection. The night window above ends at
                // dayStart+12h (≈ noon), so an afternoon/evening workout sits outside it and was only
                // detected once a later pass re-read it through the next night window , a ~day lag. This
                // [localMidnight, localMidnight+24h) read (today: clamped to `now` by the store) lets the
                // detector see the whole day, so a 5 pm run shows up on the same day.
                let dayGrav: [GravitySample]
                if let slice = AnalyticsEngine.daySliceFromNight(grav, nightLo: from, nightHi: to,
                                                                 dayLo: dayMid, dayHi: dayEnd, ts: { $0.ts }) {
                    dayGrav = slice
                } else {
                    dayGrav = (try? await store.gravitySamples(deviceId: owner, from: dayMid, to: dayEnd, limit: 200_000)) ?? []
                }

                // CONSUME (#531 / #175): the strap's OWN band sleep_state for the night window as timestamped
                // (ts, state) samples, so the H7 morning-stillness guard can confirm a borderline re-onset
                // against the strap's OWN scored band, AND analyzeDay can grid it per session for persistence.
                // #175 wired the RAW `sleepStateSample` stream end to end: read it directly from `owner` (the
                // strap that owns this night) so it is available THIS pass, not one pass behind, and it comes
                // from the real offload rather than a read-its-own-write of the per-session JSON. Empty on a
                // WHOOP 4.0 (no band_sleep_state stream) or an unbanded window → the guard falls back to the HR
                // bar and no per-session state is persisted. Honest: only real banded epochs are ever surfaced.
                // Fall back to the prior pass's persisted per-session state when the raw stream is absent (an
                // older DB banded before the v21 stream landed), so a legacy install keeps the H7 confirm.
                var bandSleepState = (try? await store.sleepStateSamples(deviceId: owner, from: from, to: to))?
                    .map { (ts: $0.ts, state: $0.state) } ?? []
                if bandSleepState.isEmpty {
                    bandSleepState = await Self.bandSleepStateSamples(computedId: computedId,
                                                                     from: from, to: to, store: store)
                }

                // #690: read the experimental-V2 toggle ONCE here (off the detached executor, matching the
                // Repository self-heal call site) and capture the Bool, so the Settings toggle now drives the
                // NORMAL detected-night staging path , not only the userEdited self-heal restage.
                // V2 is the default staging engine for EVERY strap (the toggle defaults on); turn it off to
                // fall back to V1. WHOOP 4.0 is unvalidated either way — V2 can over-stage on sparse motion
                // (#319) and V1 can badly UNDER-stage deep/REM (kavemang, #347), so neither is proven; the
                // toggle is the honest escape until real 4.0 ground truth settles it (#271/#319). Matches the
                // self-heal restage below, which reads the same toggle.
                let useSleepStagerV2 = PuffinExperiment.experimentalSleepV2Enabled
                // #364 follow-up: read the motion-aware wake refinement toggle the same way (once, off the
                // detached executor). Default OFF — see `PuffinExperiment.motionAwareWakeEnabled`. It only
                // ever runs AFTER whichever stager above just ran, and self-gates on the night's observed
                // gravity + step density, so flipping it on is a no-op for any night too sparse to trust.
                let useMotionAwareWake = PuffinExperiment.motionAwareWakeEnabled

                // Already OFF the main actor , score directly (the prior nested `Task.detached` here only
                // existed to hop off the main actor; the whole loop now runs off it, so the score is computed
                // inline with the identical inputs and identical result).
                // Sleep & Rest test mode (E5): a per-day collector for the gate trace + Rest sub-score line,
                // built ONLY when the mode is active. nil otherwise = analyzeDay's byte-identical default path.
                var sleepTrace: [String] = []
                let traceSink: ((String) -> Void)? = sleepTraceActive ? { sleepTrace.append($0) } : nil
                // HRV mode (#141): a per-day collector for the nightly per-window RMSSD + summary; nil = default.
                var hrvTrace: [String] = []
                let hrvTraceSink: ((String) -> Void)? = hrvTraceActive ? { hrvTrace.append($0) } : nil
                // #804 Fix A: when this day's owner is a device that sends NO usable gravity vector — so the
                // motion detector can't stage the night and it scored blank — AND it has persisted its OWN
                // hypnogram under its device namespace (an Oura ring's SleepNet night, #773), hand that
                // hypnogram to analyzeDay so the night scores. Gated on absent gravity (`grav.count < 2` — a
                // ring streams zero; a WHOOP always streams a gravity vector, sparse-but-present on a 4.0) plus
                // a non-canonical-WHOOP-import owner, so WHOOP straps and the "my-whoop" import namespace are
                // untouched; analyzeDay still lets a DETECTED session win where the two overlap. Reconstruct the
                // pure SleepSession from each stored CachedSleepSession (a minute-dict import row decodes to
                // nothing and is skipped, so only real stage timelines are injected).
                // #804 Fix A + #1801. Two different questions share the "this day has no motion" gate.
                //
                // #804 hands over a device's OWN persisted hypnogram (an Oura ring's SleepNet night) and is
                // deliberately not applied to the import namespace. #1801 stages from heart rate when there
                // is no hypnogram at all — and must NOT inherit #804's owner exclusion, which is the bug
                // this replaces: `resolveDayOwner` returns the imported id whenever the owner source is
                // absent or the candidates collapse to it, so on a live 5/MG install the whole branch was
                // skipped before any heart rate was looked at.
                //
                // The stored lookup now runs for every no-motion day, so "nothing else knows about this
                // night" is checked rather than assumed. A day that HAS stored sessions is left alone
                // whoever owns it.
                let providedSleep: [SleepSession]
                if grav.count < 2 {
                    let persisted = (try? await store.sleepSessions(deviceId: owner, from: from, to: to,
                                                                    limit: 4000)) ?? []
                    let stored = persisted.compactMap { AnalyticsEngine.sleepSession(fromProvided: $0) }
                    if owner != Repository.whoopSource, !stored.isEmpty {
                        traceSink?(SleepStager.GateTrace.hrOnlyGateLine(
                            attempted: false, reason: "stored-hypnogram",
                            gravRows: grav.count, storedNights: stored.count))
                        providedSleep = stored
                    } else if !stored.isEmpty {
                        traceSink?(SleepStager.GateTrace.hrOnlyGateLine(
                            attempted: false, reason: "stored-sessions-exist",
                            gravRows: grav.count, storedNights: stored.count))
                        providedSleep = []
                    } else {
                        // Reachable for ANY owner now, which widens this past the 5/MG it was built for:
                        // a WHOOP 4.0 day that banked nothing at all also lands here, where the owner
                        // check previously blocked it. A normal 4.0 day is untouched — it streams
                        // gravity, so it never reaches this gate.
                        traceSink?(SleepStager.GateTrace.hrOnlyGateLine(
                            attempted: true, reason: "no-motion-no-hypnogram",
                            gravRows: grav.count, storedNights: 0))
                        providedSleep = SleepStager.hrOnlySessions(hr: hr, rr: rr, resp: resp,
                                                                   traceSink: traceSink)
                    }
                } else {
                    providedSleep = []
                }

                let corrected = correctedSleep[day]?.sessions ?? []
                let knownSleep = corrected + providedSleep.filter { p in
                    !corrected.contains { $0.start < p.end && p.start < $0.end }
                }

                let tScore0 = Date()
                dayPrepSeconds += tScore0.timeIntervalSince(tPrep0)
                // #1770 follow-up: the Effort ring's funnel. Collected here rather than sent straight
                // to `diagnosticSink`, because that sink is main-actor isolated and this loop is not —
                // the same reason `hrvDiag` is carried on the scan and replayed below. A local buffer
                // crosses no actor.
                var strainDiagLines: [String] = []
                // How much of this night NOOP actually holds, measured against a CLOCK-derived window (see
                // `nightCoverageWindow`). Confidence only: `analyzeDay` threads it to `ScoreConfidence` for
                // Rest and Charge so a partly-synced night is marked rather than presented as solid. No
                // score reads it, and a day whose window cannot be formed passes nil, which fails open.
                let coverageWindow = Self.nightCoverageWindow(dayStart: dayStart, now: now)
                let coveredSeconds = Self.nightHrCoveredSeconds(hr: hr, window: coverageWindow)
                let nightWindowSeconds = coverageWindow.map { $0.end - $0.start }
                let nightCoverage = ScoreConfidence.nightCoverageFraction(
                    coveredSeconds: coveredSeconds, windowSeconds: nightWindowSeconds)
                let res = AnalyticsEngine.analyzeDay(day: day,
                                                     strainDiag: { strainDiagLines.append($0) },
                                                     hr: hr, rr: rr, resp: resp,
                                                     vendorResp: vendorResp, gravity: grav,
                                                     steps: steps, dayHr: dayHr, daySteps: daySteps,
                                                     dayGravity: dayGrav,
                                                     knownWorkoutWindows: dayKnownWorkouts,
                                                     skinTemp: skin,
                                                     skinTempFamily: skinFamily,   // #938
                                                     skinTempAnchorRaw: skinAnchorRaw,   // #938 second capture
                                                     skinTempWornToleranceSec: skinWornToleranceSec,   // #1467
                                                     spo2: spo2,                   // #93
                                                     profile: up, baselines: baselines1, maxHROverride: maxHR,
                                                     tzOffsetSeconds: dayOffset, wristOff: wristOff,
                                                     sleepNeedHours: sleepNeedHours,
                                                     sleepConsistency: sleepConsistency,
                                                     habitualMidsleepSec: habitualMidsleepSec,
                                                     bandSleepState: bandSleepState,
                                                     // #690: thread the V2 toggle into the NORMAL staging path so
                                                     // it affects detected nights, not just the self-heal restage.
                                                     useSleepStagerV2: useSleepStagerV2,
                                                     // Nightly-metrics rework (O1): personal overnight HR band.
                                                     sleepHRBaseline: sleepHRBaseline,
                                                     // #364 follow-up: same threading for the motion-aware wake
                                                     // refinement post-pass.
                                                     useMotionAwareWake: useMotionAwareWake,
                                                     // #804 Fix A: the owner's own device-provided hypnogram
                                                     // (empty for WHOOP / non-ring days → default path).
                                                     providedSleep: knownSleep,
                                                     // The wearer has said when the night was.
                                                     findNightInHeartRate: correctedSleep[day]?.isNight != true,
                                                     // Night coverage -> Rest/Charge confidence only.
                                                     nightCoveredSeconds: coveredSeconds,
                                                     nightWindowSeconds: nightWindowSeconds,
                                                     traceSink: traceSink,
                                                     hrvTraceSink: hrvTraceSink,
                                                     // Per-window HRV detail ONLY for the most-recent night
                                                     // (dayStart == today's local midnight), so the 5000-line
                                                     // ring buffer isn't flooded; every night keeps the summary.
                                                     hrvWindowDetail: dayStart == nowLocalMidnight,
                                                     deepHrvWindow: deepHrvWindow,
                                                     effortMethod: effortMethodGlobal)
                dayScoreSeconds += Date().timeIntervalSince(tScore0)
                // Last night only: what the store holds for it, so a screen without a night can say why.
                if dayStart == nowLocalMidnight, let window = coverageWindow {
                    NightEvidence.measure(day: day, hr: hr, rr: rr, gravity: grav, window: window,
                                          offWrist: AnalyticsEngine.offWristIntervals(events: wristEvents,
                                                                                      windowEnd: to)).save()
                }
                // #195: whole-night HRV cleaning-pipeline summary for the always-on strap log, so a "reads ~2x
                // too high" report is triageable without the HRV test mode: RMSSD vs SDNN (rmssd >> sdnn =
                // beat-to-beat jitter surviving the ectopic filter, not real HRV), meanNN as an HR sanity-check,
                // and how many R-R intervals survived cleaning (a low count also flags the sparse-capture /
                // calibration side — `nInput` is set before the min-beats gate, so a sparse night still shows
                // its count with rmssd=nil). A SEPARATE analyzer pass over the in-sleep R-R — does NOT touch the
                // shipped windowed avgHrv. Built here (loop 1) where `rr` is in scope, but EMITTED in the
                // main-actor replay loop below (diagnosticSink is main-actor isolated), carried on `hrvDiag`.
                // Byte-identical to the Kotlin line.
                let sleepRrRows = rr.filter { r in res.cachedSleep.contains { r.ts >= $0.startTs && r.ts < $0.endTs } }
                let sleepRr = sleepRrRows.map { Double($0.rrMs) }
                let hrvDiag: String?
                let hrvOverCounted: Bool?   // #1118: nil = no in-sleep R-R (no HRV to caveat)
                // #1331: the RSA gate's inputs, carried to the resp diagnostic below. Declared out here because
                // the HRV block is one scope deeper; a night with no sleep R-R leaves them nil and the resp line
                // falls back to its original one-field form.
                var respGateAcc: Double?
                var respGateIntegrity: String?
                if sleepRr.isEmpty {
                    hrvOverCounted = nil
                    // #1244: no in-sleep R-R means no HRV summary. If the whole night also detected NO
                    // session (past the ≥200-HR gate → this is the "HR tracked, no sleep" case), carry a
                    // counts-only reason line on the SAME loop-1 diagnostic channel (emitted in the
                    // main-actor replay below) so the report says WHY the stager found nothing. `window` is
                    // the read span in whole hours (30 h back → next local midnight, or +18 h for today).
                    if res.cachedSleep.isEmpty {
                        // from/to are Int unix seconds; the span is always a whole-hour multiple
                        // (30 h + 24 h, or 30 h + 18 h), so integer division is exact. Matches Kotlin.
                        let windowHours = (to - from) / 3_600
                        hrvDiag = Self.sleepDetectNoNightLogLine(
                            day: day, hrCount: hr.count, rrCount: rr.count, respCount: resp.count,
                            gravCount: grav.count, stepCount: steps.count,
                            providedCount: providedSleep.count, windowHours: windowHours,
                            skinCount: skin.count)
                            // What the strap's own "taken off" events claim: a lost "back on" hid whole nights.
                            + " offWrist=" + wristOff.map { "\(($0.end - $0.start) / 60)m" }.joined(separator: "+")
                    } else {
                        hrvDiag = nil
                    }
                } else {
                    let h = HRVAnalyzer.analyze(rawRR: sleepRr)
                    func ms(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "nil" }
                    let rej = h.nInput > 0 ? String(format: "%.0f", 100 * (1 - Double(h.nClean) / Double(h.nInput))) : "0"
                    // #257: coverage (sum of NN ÷ wall-clock span; > 1.0 is impossible without double-counted
                    // R-R) + exact-duplicate beat count, so a "reads ~2x too high" report is self-diagnosing
                    // from the always-on log instead of hand-computing beat density.
                    let ts = sleepRrRows.map { $0.ts }
                    // Computed ONCE and reused for both the formatted field and the verdict below:
                    // collapsedCoverage sorts and de-dups the whole night's R-R (tens of thousands of rows
                    // on a dense capture), and this runs per day across a full re-score.
                    let covVal = HRVAnalyzer.rrCoverage(tsSec: ts, rrMs: sleepRr)
                    let cov = String(format: "%.2f", covVal)
                    // #550: collapsedCov previews a same-second R-R de-dup — well below `coverage` ⇒ the
                    // over-count is same-second (a dedup fix would work); still high ⇒ cross-second overlap.
                    let colCovVal = HRVAnalyzer.collapsedCoverage(tsSec: ts, rrMs: sleepRr)
                    let colCov = String(format: "%.2f", colCovVal)
                    let dup = HRVAnalyzer.duplicateBeatCount(tsSec: ts, rrMs: sleepRr)
                    // #550: state the CONCLUSION, not just the evidence. Reading coverage against
                    // collapsedCov is what distinguishes a same-second over-count (a de-dup would fix it)
                    // from a cross-second one (it would not) — a rule that lived only in the comment above,
                    // so triaging an "HRV reads ~2x high" report required knowing it. Now the line says which.
                    let verdict = HRVAnalyzer.classifyCoverage(coverage: covVal, collapsed: colCovVal)
                    // #550 follow-up: having stated the conclusion, ACT on it. SDNN is a spread over every
                    // interval, so an over-counted night inflates it directly — a ring whose banked R-R
                    // covers 1.25x its wall-clock reads ~197 ms across a sleeping night, against a 40-100 ms
                    // physiological range. Printing that number beside the verdict that says it cannot be
                    // trusted invites it to be read as a measurement, so it is withheld instead; the
                    // `rrIntegrity=` field on the same line says why. meanNN is NOT withheld: mean rate
                    // survives an over-count. RMSSD is not withheld FROM THIS LINE either, but it no longer
                    // reaches the card, the daily row or the baseline on an over-counted night — the gate
                    // that stops it lives in `SleepStager.sessionAvgHRV` (#1118). Printing the computed
                    // value here while the app refused to use it is a known wart, held back to keep this
                    // line byte-identical to the Kotlin twin, whose method budget has no room for it.
                    // P7' follow-up: the over-count verdict is necessary but NOT sufficient. The
                    // 2026-08-06 Oura night measured coverage 1.03 / `plausible` — no duplication at
                    // all, its records tiling the timeline at a fill ratio of 0.990 — and still printed
                    // SDNN 174 ms. A BANKED stream stamps a whole record of intervals on one timestamp,
                    // so its stored values are a decomposition of a record period, not beat-to-beat
                    // measurements: the per-record SUM is right to ~1% (meanNN and RHR stay correct and
                    // WHOOP-validated) while the individual intervals are not. Gate on that too.
                    let accVal = HRVAnalyzer.beatAccurateFraction(tsSec: ts, rrMs: sleepRr)
                    respGateAcc = accVal
                    let acc = String(format: "%.2f", accVal)
                    let sdnnField = HRVAnalyzer.beatSpreadIsTrustworthy(verdict)
                        && HRVAnalyzer.beatValuesAreTrustworthy(beatAccurateFraction: accVal)
                        ? "\(ms(h.sdnn))ms" : "withheld"
                    var diagLine = "hrv diag day=\(res.daily.day) rmssd=\(ms(h.rmssd))ms sdnn=\(sdnnField) "
                        + "meanNN=\(ms(h.meanNN))ms rr=\(h.nInput)/\(h.nClean) rejected=\(rej)% coverage=\(cov) collapsedCov=\(colCov) dupBeats=\(dup) "
                        + "beatAccurate=\(acc) "
                        + "rrIntegrity=\(verdict.rawValue)"
                        respGateIntegrity = verdict.rawValue
                    // #1008: on an OVER-COUNT night only, append a raw-row sample around the densest second
                    // (carried as a second \n-joined line, split back apart at the emit site) so the
                    // over-count's MECHANISM is readable from the always-on log — clean nights stay quiet.
                    // srcChannel rides from the read model. Byte-identical to the Kotlin `hrv rrsample` line.
                    if verdict == .crossSecondOverCount || verdict == .sameSecondOverCount {
                        // Built ONCE for all three diagnostics below. Each call materialised its own copy
                        // of the night's ords — ~70k elements, on a path that runs ~21 times per
                        // analyzeRecent, every 15 minutes — so two of the three were pure waste. (#1510)
                        let rrOrds = sleepRrRows.map { $0.ord }
                        let sample = HRVAnalyzer.densestSecondWindowSample(
                            tsSec: ts, rrMs: sleepRr, srcCodes: sleepRrRows.map { $0.srcChannel?.rawValue },
                            ords: rrOrds)
                        if !sample.isEmpty { diagLine += "\nhrv rrsample day=\(res.daily.day) \(sample)" }
                        // #1331/#1008: the sample above shows ords for a handful of seconds; this counts
                        // them across the WHOLE night, which is what decides whether the fix belongs at
                        // ingest. Kotlin twin.
                        let deliveries = HRVAnalyzer.deliveryHistogram(
                            tsSec: ts, rrMs: sleepRr, ords: rrOrds)
                        if !deliveries.isEmpty { diagLine += "\n\(deliveries) day=\(res.daily.day)" }
                        // #1505: the histogram above counts deliveries per second but never compares what
                        // they wrote. If the live and historical copies are the same beat in two units, a
                        // duplicated second holds two values 1024/1000 apart; if they are different beats,
                        // the ratios scatter. One pair cannot tell those apart — a night's worth can.
                        // Measurement only, takes no view on the answer. Kotlin twin.
                        let dupPairs = HRVAnalyzer.duplicatePairRatios(
                            tsSec: ts, rrMs: sleepRr, ords: rrOrds)
                        if !dupPairs.isEmpty { diagLine += "\n\(dupPairs) day=\(res.daily.day)" }
                        // #1331/#1008/#1118 SHADOW: log the DEDUPED stream's HRV + coverage + beat-accuracy
                        // beside the raw (above), so the candidate two-channel de-dup can be validated
                        // against WHOOP's own numbers and @artemc's Polar H10 BEFORE it becomes the read
                        // path. Instrumentation only — the shipped HRV/resp is unchanged. If de-dup works:
                        // coverage→~1.0, beatAccurate high (would pass #1127's RSA gate → resp returns, the
                        // #1331 fix), and rmssd/sdnn become physiological + should match WHOOP. Kotlin twin.
                        // Two candidates so validation isn't confounded: EXACT-dup collapse (rrTolMs 0 —
                        // same ts AND same value, provably no real-beat loss) is the safe floor; the ~40 ms
                        // same-second collapse is the aggressive UPPER BOUND (it also catches the two-channel
                        // twins but can over-merge two real neighbours whose values sit within 40 ms). The
                        // real de-dup lives between them; the log shows both so we can see where.
                        // #1331 RETIRED (two of them). `xsec` — the 40 ms collapse widened to a 1-second
                        // window — was a strict UPPER BOUND that over-merges real beats, kept only to size
                        // how far a cross-second collapse COULD get. It has now produced that number in the
                        // field: covXsec 0.80 with beatAccXsec 0.26, i.e. it eats real beats exactly as its
                        // own comment predicted. And the same-second TOLERANCE SWEEP (20/34/60) was sizing a
                        // fix already ruled out — every affected night reads `crossSecondOverCount`, so no
                        // same-second tolerance can reach duplicates that straddle the boundary.
                        //
                        // Both cost real work on the phones least able to spare it: this block runs for
                        // EVERY night of an affected strap, `analyzeRecent` re-scores ~21 days every 15
                        // minutes, and each `collapseOverCount` SORTS the night's ~50-70k intervals. Six
                        // sorts per night became two. What survives is the honest floor (`ex`, exact
                        // duplicates only — provably no real-beat loss) and the incumbent candidate (`dd`,
                        // 40 ms same-second). The delivery histogram above supersedes what both retired
                        // measurements were reaching for, and costs one pass instead of nine.
                        let ex = HRVAnalyzer.collapseOverCount(tsSec: ts, rrMs: sleepRr, rrTolMs: 0)
                        let dd = HRVAnalyzer.collapseOverCount(tsSec: ts, rrMs: sleepRr)
                        let hDd = HRVAnalyzer.analyze(rawRR: dd.rrMs)
                        let covEx = HRVAnalyzer.rrCoverage(tsSec: ex.tsSec, rrMs: ex.rrMs)
                        let covDd = HRVAnalyzer.rrCoverage(tsSec: dd.tsSec, rrMs: dd.rrMs)
                        let accDd = HRVAnalyzer.beatAccurateFraction(tsSec: dd.tsSec, rrMs: dd.rrMs)
                        diagLine += "\nhrv dedup day=\(res.daily.day) exactN=\(ex.rrMs.count)/\(sleepRr.count) "
                            + "covExact=\(String(format: "%.2f", covEx)) | ch40N=\(dd.rrMs.count) "
                            + "cov40=\(String(format: "%.2f", covDd)) beatAcc40=\(String(format: "%.2f", accDd)) "
                            + "rmssd40=\(ms(hDd.rmssd))ms sdnn40=\(ms(hDd.sdnn))ms meanNN40=\(ms(hDd.meanNN))ms "
                            + "| collapse candidates only; the DELIVERY histogram above sizes the fix"
                        // #1118 sweep: the same-second collapse at a range of tolerances, so a capture shows
                        // WHICH tolerance the over-count actually responds to instead of only the one 40 ms
                        // point. 34 ms is the two-optical-channel twin spacing; 0 is exact-duplicates-only.
                        // The 0 and 40 points are NOT recomputed: `ex` and `dd` above ARE those collapses
                        // (`collapseOverCount`'s default tolerance is 40), and each collapse sorts the night's
                        // intervals — ~50k on an over-count night. Reusing them keeps the sweep to three extra
                        // passes instead of five on a block that runs for EVERY night of an affected strap,
                        // inside the per-day rescore loop #836 already had to slim down. Twin of Kotlin.
                    }
                    hrvDiag = diagLine
                    // #1118: flag this night's HRV as over-counted (same verdict the diag logs) so the
                    // HRV card can mark the reading unverified until the two-channel de-dup lands.
                    hrvOverCounted = (verdict == .crossSecondOverCount || verdict == .sameSecondOverCount)
                }
                // ── Steps test mode: 5/MG raw-counter trace ──────────────────────────────────────────────
                // Only built when the Steps mode is on (the gate was read once before the loop). Recomputes
                // the SAME wrap-aware @57 sum analyzeDay just ran, over the SAME `daySteps` calendar-day
                // stream, so the reported scaledSteps equals the day's steps_est, so the trace cannot diverge.
                // Pure inputs, carried out so the main actor replays it tagged `.steps` in per-day order.
                var stepsTrace: [String] = []
                // #807 — only a counter strap (WHOOP 5/MG) banks step samples; a WHOOP 4.0 has none, so
                // without the daySteps guard the trace spams "counterSamples=0 (need >=2 for a delta)" every
                // day and buries the motion-volume calibration trace that actually explains a 4.0's steps.
                // Mirrors the Android IntelligenceEngine guard (stepsTraceSink != null && daySteps.isNotEmpty()).
                if stepsTraceActive && !daySteps.isEmpty {
                    stepsTrace = StepsEstimateEngine.rawCounterTrace(
                        daySteps: daySteps, dayKey: day, tzOffsetSeconds: dayOffset,
                        ticksPerStep: up.stepTicksPerStep)
                }
                // ── RHR floor-vs-mean diagnostic (#691) ────────────────────────────────────────────────
                // Make the recurring "NOOP's resting HR reads LOWER than my sleeping-HR app" reports
                // explainable from the strap log instead of a guess. The two numbers measure different
                // things BY DESIGN, not a bug: NOOP's `restingHr` is the WHOOP-style FLOOR (the lowest
                // sustained 5-min in-bed level , SleepStager picks the min 5-min rolling-mean HR per session,
                // and the day takes the .min() across them), whereas a "sleeping HR" app reports the night
                // MEAN over the whole asleep span. The mean always sits above the floor, so NOOP looking
                // lower is correct. Log BOTH so a report ships proof of the gap. Mean is computed over the
                // SAME matched in-bed span the floor came from (so they're directly comparable); a night
                // with no banked floor (no matched sleep) logs nil and the line is skipped. Logging only ,
                // no scoring change. Counts/bpm only; no timestamps or PII (LiveState.append also scrubs).
                // Computed here (pure inputs) and carried out so the main actor can replay it through
                // `diagnosticSink` in the SAME per-day order , the sink is a MainActor-bound closure.
                var rhrLine: String?
                var rhrBinLine: String?
                if let floor = res.daily.restingHr {
                    let inBedBpms = hr.filter { s in
                        res.cachedSleep.contains { s.ts >= $0.startTs && s.ts < $0.endTs }
                    }.map { $0.bpm }
                    rhrLine = Self.rhrFloorMeanLogLine(day: res.daily.day, floor: floor, inBedBpms: inBedBpms)
                    // #1943: conformance check that the gate `sessionRestingHR` now applies agrees with
                    // the shipped floor. Silent when the gate is correctly applied.
                    rhrBinLine = SleepStager.rhrBinGateLogLine(
                        day: res.daily.day,
                        sessions: res.cachedSleep.map { ($0.startTs, $0.endTs) },
                        hr: hr, shippedFloor: floor)
                }
                // #1331 respiratory diagnostic — a run of nil nights localises when it stopped. Same
                // pure-compute-here / replay-on-main-actor path as rhrLine.
                let respLine: String? = Self.respRateLogLine(day: res.daily.day,
                                                            respRateBpm: res.daily.respRateBpm,
                                                            beatAccurate: respGateAcc,
                                                            rrIntegrity: respGateIntegrity)
                // #103/queue-11a: SpO₂ candidate nightly mean. Only computed when the display toggle is
                // ON, and the transform is device-conditional (#1086-style brand lookup, matching
                // `skinTempWornToleranceSec`'s idiom just above): a WHOOP owner averages the in-band
                // (70–100) `spo2_candidate_82` V18Aux byte; an Oura owner averages the ring's own `0x6F`
                // SpO2 (`spo2`, already fetched above for `nightlySpo2RawMeans`) through the ceiling@100
                // transform — see `AnalyticsEngine.nightlySpo2CeilingMean`'s doc for why ceiling@100 is
                // queue 11a's starting choice. nil on a WHOOP 4.0 (no v18 aux stream) with no candidate
                // decode, an Oura night with no in-window plausible sample, or when the toggle is OFF.
                // The mean is written to metricSeries as "spo2_candidate" in pass 2, never to `spo2Pct` —
                // the guard test `testHistoricalV18OpticalFieldsAreNotNamedPhysiologically` enforces that
                // boundary for the WHOOP path.
                var spo2CandidateMean: Int? = nil
                if spo2CandidateDisplayOn {
                    // Through the catalog, NOT `regDevices…?.brand == "Oura"`. Kotlin resolves this with
                    // `DeviceBrandCatalog.isOura(owner)` — id-PREFIX to `sourceKind` — and the Swift twin is
                    // byte-identical, so the brand-string compare that shipped here made the two platforms
                    // key on different things: a device with an `oura-` id but no registry row (or a row
                    // whose brand text differs) was Oura on Android and not on iOS, so Android computed the
                    // ceiling@100 candidate and iOS did not. `Repository.activeDeviceIsOura` already routes
                    // through the catalog for exactly this reason ("rather than an ad-hoc 'oura' literal").
                    let ownerIsOura = DeviceBrandCatalog.isOura(owner)
                    if ownerIsOura {
                        if let cand = AnalyticsEngine.nightlySpo2CeilingMean(res.sleepSessions, spo2: spo2) {
                            spo2CandidateMean = cand.mean
                        }
                    } else {
                        let auxSamples = (try? await store.v18AuxSamples(
                            deviceId: owner, from: from, to: to, limit: 200_000)) ?? []
                        if !auxSamples.isEmpty {
                            if let cand = AnalyticsEngine.nightlySpo2CandidateMean(res.sleepSessions, aux: auxSamples) {
                                spo2CandidateMean = cand.mean
                            }
                        }
                    }
                }
                // #1169 SHADOW METRIC (instrumentation only): the primary-session MEAN resting HR, recorded
                // beside the shipped nightly HR FLOOR (daily.restingHr = min per session) so the mean-vs-floor
                // comparison the issue asks for accrues on real devices. NEVER shown and NEVER fed to any
                // score; #1174's definition is unchanged — this only records its per-night output. The
                // windowing + delegation lives in the byte-identical, tested `AnalyticsEngine`.
                let (primarySessionRHR, primarySessionRHRCoverage) =
                    AnalyticsEngine.primarySessionRestingHRWithCoverage(sessions: res.sleepSessions, hr: hr)
                let scan = DayScan(result: res, rhrLine: rhrLine, rhrBinLine: rhrBinLine,
                                   respLine: respLine,
                                   readOwner: owner, hrRows: hr.count,
                                   sleepTrace: sleepTrace, stepsTrace: stepsTrace, hrvTrace: hrvTrace,
                                   hrvDiag: Self.mergedDayDiag(hrvDiag, strainDiagLines),
                                   spo2Candidate: spo2CandidateMean,
                                   hrvOverCounted: hrvOverCounted,
                                   primarySessionRHR: primarySessionRHR,
                                   primarySessionRHRCoverage: primarySessionRHRCoverage,
                                   nightCoverage: nightCoverage)
                // #1005: cache this freshly-scored scan under its per-day key (only when the day was
                // cache-eligible this pass, i.e. a registered WHOOP owner with no trace active). Reused
                // days `continue`d above and never reach here, so the cache only ever holds fresh scans.
                if let key = dayCacheKey {
                    dayScanCacheLocal[day] = (key: key, scan: scan)
                    dayCacheCacheable += 1
                }
                out.append(scan)
            }
            // #1005: prune the reuse cache to the current 21-day window (the oldest day ages out at
            // midnight) and carry a one-line reuse diagnostic on the same channel as the skipped-day lines.
            let dayCacheWindow = Set(scanDays.map {
                AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970), offsetSec: $0.utcOffsetSeconds) })
            if !recentOnly { dayScanCacheLocal = dayScanCacheLocal.filter { dayCacheWindow.contains($0.key) } }
            if let line = skippedSleepDaysLine(skippedSleepDays, minHrSamples: IntelligenceEngine.minHrSamples) {
                skippedDayLines.append(line)
            }
            // #1538: the denominator is the number of CACHEABLE days this pass (reused + freshly cached),
            // not `maxDays`. A day that never reaches the cache — an import/ring owner, an active Test-Centre
            // trace, an unreadable fingerprint, or a night under the ≥200-sample floor — can never be reused,
            // so counting it against the ratio made a healthy cache look broken and put a floor under how
            // good the number could ever get. On a store with gaps the old form could not reach `21/21` even
            // in principle, which is exactly the misreading #1538 opened with.
            // #2073: the miss tally rides the same line. Absent when nothing was cached to miss, so a
            // first pass and a healthy pass both read exactly as before.
            var missBy = ""
            if !dayCacheMissBy.isEmpty {
                let parts = dayCacheMissBy.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
                missBy = " missBy=" + parts.joined(separator: ",")
            }
            skippedDayLines.append("analyzeRecent dayCache reused=\(dayCacheReused)/"
                                   + "\(dayCacheReused + dayCacheCacheable) "
                                   + "size=\(dayScanCacheLocal.count) days=\(maxDays)\(missBy)")
            // #1538: where the pass actually goes. `prep` is the nine windowed store reads plus the
            // session matching between them; `score` is `analyzeDay`. The two do not sum to the pass
            // total — pass 2, the baseline folds and the reconciliation are outside this loop — so read
            // them as a RATIO, which is the only thing the question needs. Reads dominating means the
            // 54-hour window on a 24-hour stride (each row materialised ~2.25x per pass) is worth
            // narrowing; `analyzeDay` dominating means it is not, whatever the row counts look like.
            skippedDayLines.append("analyzeRecent cost prep=\(Int(dayPrepSeconds * 1000))ms "
                                   + "score=\(Int(dayScoreSeconds * 1000))ms")
            // #1538: what the sliding windows saved, beside the line the decision to build them was made
            // from. A pass where `served` is ~0 means they are declining (truncation, an owner flip, or a
            // gap left by a dayCache hit) and the reads are back to what they were — the honest outcome
            // rather than a silent one. Byte-identical to the Kotlin `analyzeWindowsLogLine`.
            skippedDayLines.append(WindowedStreamPlan.logLine(
                hrRead: hrWindow.rowsRead, hrServed: hrWindow.rowsServed,
                hrTruncated: hrWindow.truncatedReads,
                rrRead: rrWindow.rowsRead, rrServed: rrWindow.rowsServed,
                rrTruncated: rrWindow.truncatedReads,
                hrOwnerFlips: hrWindow.ownerFlips, rrOwnerFlips: rrWindow.ownerFlips,
                hrReuseOff: hrWindow.reuseOffReads, rrReuseOff: rrWindow.reuseOffReads))
            return (out, skippedDayLines, dayScanCacheLocal)
        }.value
        // #1005: write the loop's updated reuse cache back to the (main-actor) stored property. The pass ran
        // to completion above (`.value` awaited), so there is no concurrent access.
        if !historical { dayScanCache = updatedDayScanCache }
        // #1538: the pass after the day loop was never measured. The cost line above brackets the loop and
        // is emitted the moment it returns, so a pass whose time went somewhere later reported a small
        // prep/score and no account of the rest — which is where the steps calibration was re-folding sixty
        // days of gravity every pass, unseen. Stamp each phase as it completes; `AnalysisPhaseTally` renders
        // them in execution order beside `re-score: done`. `Date()` matches the clock the loop's own tally
        // uses, and the formatter floors a backwards clock step at zero.
        var postLoopPhases: [(name: String, seconds: Double)] = []
        var postLoopMark = Date()
        func markPostLoopPhase(_ name: String) {
            let now = Date()
            postLoopPhases.append((name: name, seconds: now.timeIntervalSince(postLoopMark)))
            postLoopMark = now
        }

        // #714: replay each skipped day's diagnostic now that we're back on the main actor (diagnosticSink
        // is MainActor-bound). Always-on , not gated behind a test mode, mirroring the Kotlin `diag` sink.
        for line in skippedDayLines { diagnosticSink?(line, nil) }

        // CAPTURE-B (#814/#799): per-day resolved READ owner + that owner's HR-row count, keyed by day, so
        // the second pass (which has the provenance sets) can emit the universal `dayOwner …` line. The
        // owner is the id this day was actually scored/read from; the registry active id is what the WRITE
        // side uses; when they DIVERGE on a day that has data, that's the #814 read/write split made
        // visible in every export.
        var readOwnerByDay: [String: (owner: String, hrRows: Int)] = [:]
        var resolvedScoreOwnerByDay: [String: String] = [:]
        // #103: SpO₂ candidate @82 nightly mean per day, carried from pass 1 for metricSeries persistence.
        var spo2CandidateByDay: [String: Int] = [:]
        // #1118: per-day HRV over-count flag, carried from pass 1 for metricSeries persistence. nil (absent)
        // for a night with no in-sleep R-R; otherwise true/false, so a re-score always overwrites the row.
        var hrvOverCountByDay: [String: Bool] = [:]
        // #1169: primary-session mean RHR shadow metric per day, carried from pass 1 for metricSeries persistence.
        var primarySessionRHRByDay: [String: Double] = [:]
        // #1169: its coverage inputs (valid-sample count + primary-session duration), same lifetime as the mean.
        var primarySessionRHRCoverageByDay: [String: PrimarySessionRestingHR.Coverage] = [:]
        // The share of each day's clock-derived night window that carried HR, carried from pass 1 so pass 2
        // re-derives the Charge confidence against the SAME coverage the night was scored with, and so the
        // three per-score tiers can be persisted beside the scores. Absent day = coverage unmeasured.
        var nightCoverageByDay: [String: Double] = [:]
        // The per-score confidence tiers actually written for each day, so `restPoints` below persists the
        // tier beside the score it qualifies (see `ScoreConfidence.SeriesKey`).
        var scoreConfidenceByDay: [String: (charge: ScoreConfidence, effort: ScoreConfidence,
                                            rest: ScoreConfidence)] = [:]
        // O7: the day's MEASURED waking resting HR (persisted as `WakingRestingHR.metricKey`) and the value
        // the day's energy/Effort actually used (measured, else sleep + offset — handed to the day-cycle pass).
        var wakingRhrByDay: [String: Double] = [:]
        var wakingRhrUsedByDay: [String: Double] = [:]
        // O10b: the day's active energy proper (NEAT + exercise), persisted beside the TOTAL activeKcalEst.
        var activeEnergyByDay: [String: Double] = [:]

        // Back on the main actor: fold the off-actor results into the pass-2 state in the SAME order the
        // loop produced them. Pure assignment / appends , no further store reads , so this is cheap and the
        // main actor was free during the heavy enumeration above.
        for scan in scanned {
            let res = scan.result
            readOwnerByDay[res.daily.day] = (scan.readOwner, scan.hrRows)
            resolvedScoreOwnerByDay[res.daily.day] = scan.readOwner
            nightlyHrvByDay[res.daily.day] = res.daily.avgHrv
            nightlyRhrByDay[res.daily.day] = res.daily.restingHr.map(Double.init)
            nightlyRespByDay[res.daily.day] = res.daily.respRateBpm
            nightlySkinByDay[res.daily.day] = res.nightlySkinTempC
            if let c = scan.nightCoverage { nightCoverageByDay[res.daily.day] = c }
            // Effort + Rest are final in pass 1 (neither depends on a baseline); Charge is re-derived below
            // against this day's as-of baseline, so its tier is overwritten there.
            scoreConfidenceByDay[res.daily.day] = (charge: res.chargeConfidence,
                                                   effort: res.effortConfidence,
                                                   rest: res.restConfidence)
            // #103: carry the SpO₂ candidate @82 nightly mean into pass 2 for metricSeries persistence.
            // nil when the toggle is OFF or the night had no in-band @82 readings.
            if let cand = scan.spo2Candidate {
                spo2CandidateByDay[res.daily.day] = cand
            }
            // #1118: carry the HRV over-count flag into pass 2 for metricSeries persistence.
            if let oc = scan.hrvOverCounted {
                hrvOverCountByDay[res.daily.day] = oc
            }
            // #1169: carry the primary-session mean RHR shadow metric into pass 2 for persistence.
            if let v = scan.primarySessionRHR {
                primarySessionRHRByDay[res.daily.day] = v
            }
            if let cov = scan.primarySessionRHRCoverage {
                primarySessionRHRCoverageByDay[res.daily.day] = cov
            }
            if let v = res.wakingRestingHR { wakingRhrByDay[res.daily.day] = v }
            if let v = res.wakingRestingHRUsed { wakingRhrUsedByDay[res.daily.day] = v }
            if let v = res.activeEnergyKcal { activeEnergyByDay[res.daily.day] = v }
            if let line = scan.rhrLine { diagnosticSink?(line, nil) }
            if let line = scan.rhrBinLine { diagnosticSink?(line, nil) }
            if let line = scan.respLine { diagnosticSink?(line, nil) }
            // Sleep & Rest test mode (E5): replay this day's gate-trace + Rest lines tagged `.sleep` so they
            // land under the profile tag in the export. Empty unless the mode is active.
            for line in scan.sleepTrace { diagnosticSink?(line, .sleep) }
            // HRV test mode (#141): replay this day's nightly per-window RMSSD + summary tagged `.hrv`.
            // Empty unless the HRV mode is active, so the default path emits zero `.hrv` lines here.
            for line in scan.hrvTrace { diagnosticSink?(line, .hrv) }
            // Steps test mode: replay this day's 5/MG raw-counter trace tagged `.steps`. Empty unless the
            // mode is active, so the default path emits zero `.steps` lines here.
            for line in scan.stepsTrace { diagnosticSink?(line, .steps) }
            // A corrected session comes back under its corrected start; everything below knows it by the
            // start its row is stored under.
            let rowStart = Self.editedRowStarts(healedEdits)
            scoredNights.append((daily: res.daily, strain: res.strain,
                                 cachedSleep: res.cachedSleep.map { Self.underRowStart($0, rowStart) },
                                 workouts: res.workouts, nightlySkin: res.nightlySkinTempC,
                                 sessionMotion: Self.underRowStart(res.sessionMotionByStart, rowStart),
                                 sessionSleepState: Self.underRowStart(res.sessionSleepStateByStart, rowStart),
                                 hrvDiag: scan.hrvDiag,
                                 detectionFunnel: res.detectionFunnel))
        }

        markPostLoopPhase("dayReplay")
        // ── Seed the baseline from the UNION of imported nightly history + the values just computed.
        // THIS is the BLE-only recovery fix: the "-noop" nightly avgHrv/restingHr finally feed the
        // baseline so a strap-only user crosses Baselines.minNightsSeed and recovery lights up.
        // IMPORTED values win per day: write them first, then fill ONLY days the import doesn't cover
        // (Swift has no putIfAbsent , `dict[day] == nil` is true only when the KEY is absent, so a day
        // imported with a nil avgHrv stays imported, not overwritten by the computed value).
        var histHrvByDay: [String: Double?] = [:]
        var histRhrByDay: [String: Double?] = [:]
        var histRespByDay: [String: Double?] = [:]
        for d in hist {
            histHrvByDay[d.day] = d.avgHrv
            histRhrByDay[d.day] = d.restingHr.map(Double.init)
            histRespByDay[d.day] = d.respRateBpm
        }
        // The skin baseline is folded from this pass's own nights: with few days scored, the banked nights
        // before them stand in, so the deviation (and Charge) does not lose its term.
        if recentOnly {
            let scored = Set(scanned.map { $0.result.daily.day })
            let from = AnalyticsEngine.dayString(traitStart, offsetSec: tzOffset)
            for row in (try? await store.dailyMetrics(deviceId: computedId, from: from, to: "9999-12-31")) ?? []
            where !scored.contains(row.day) {
                if let v = row.skinTempC { nightlySkinByDay[row.day] = v }
            }
        }
        Self.mergeNightlyIntoHistory(&histHrvByDay, nightlyHrvByDay)
        Self.mergeNightlyIntoHistory(&histRhrByDay, nightlyRhrByDay)
        Self.mergeNightlyIntoHistory(&histRespByDay, nightlyRespByDay)
        // THE NIGHTS NEITHER OF THOSE HOLDS. The import ends on its export day and this pass scores only its
        // own window, so a wearer whose WHOOP account was disconnected had a handful of nights to be judged
        // against, or none, and no Charge although HRV was measured. Two more records fill the gaps, never
        // overwriting a value: the app's own banked nights from BEFORE the window, then the nights WHOOP's
        // cloud delivered while it was connected (WHOOP's own readings, the scale the import has).
        let oldestScanKey = scanDays.last.map { AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970),
                                                                          offsetSec: $0.utcOffsetSeconds) }
            ?? AnalyticsEngine.dayString(oldestScanStart, offsetSec: tzOffset)
        let bankedNights = ((try? await store.dailyMetrics(deviceId: computedId, from: "0000-01-01",
                                                           to: oldestScanKey)) ?? [])
            .filter { $0.day < oldestScanKey }
        let cloudNights = (try? await store.dailyMetrics(deviceId: WhoopCloudSync.sourceId, from: "0000-01-01",
                                                         to: "9999-12-31")) ?? []
        for rows in [bankedNights, cloudNights] {
            Baselines.backfill(&histHrvByDay, with: rows.map { (day: $0.day, value: $0.avgHrv) })
            Baselines.backfill(&histRhrByDay, with: rows.map { (day: $0.day, value: $0.restingHr.map(Double.init)) })
            Baselines.backfill(&histRespByDay, with: rows.map { (day: $0.day, value: $0.respRateBpm) })
        }
        // Which SOURCE measured each night's respiration — the input `Baselines.deviceEraEpoch` (#459)
        // needs, and respiration is now a metric that requires it: a WHOOP export reports its OWN measured
        // rate (~16.1 for this history) while an Oura ring reports the rate its firmware measured (~14.6),
        // and NOOP's own RSA estimate is a third method again. Pooling them in one 28-day baseline turns a
        // strap SWITCH into a ~3σ illness-ward step against a ~0.52 bpm spread — a device artifact scored
        // as physiology, which is exactly the failure #459 named for HRV (Oura RMSSD ~120-155 ms vs WHOOP
        // ~72-112 ms).
        //
        // `resolvedScoreOwnerByDay` — THIS PASS's freshly resolved per-day owner (`resolveDayOwner`,
        // straight off `DayOwnerResolver`, BEFORE any re-homing) — must win over `hist`, not just fill its
        // gaps. `hist` is `store.dailyMetrics(deviceId: deviceId, ...)`: every row in it is already stored
        // under THIS device's own id, by construction, because that is where `analyzeRecent` writes every
        // day's result once scored — an Oura-owned day scored on a PRIOR run is filed there exactly the
        // same as a WHOOP-owned one. Filling from `hist` first (the value-priority order, correct for
        // `histRespByDay` because an import legitimately outranks a computed value) would tag that day
        // "whoop" for every re-score after its first, which is precisely the "brand is lost once a
        // wearable day is re-homed under the computed WHOOP id" trap `deviceEraEpoch`'s own contract warns
        // against — it would neuter era-scoping for any day already scored once, i.e. almost all of them in
        // steady state. `hist` still fills the days OUTSIDE this pass's scan window (older than `maxDays`),
        // where no fresher source is available and the pre-existing storage id is the best guess.
        var respSourceByDay: [String: String] = [:]
        for (day, owner) in resolvedScoreOwnerByDay { respSourceByDay[day] = owner }
        for d in hist where respSourceByDay[d.day] == nil { respSourceByDay[d.day] = deviceId }
        // rhr/resp/skin honour the Charge-wide recalibration epoch (noop.recoveryBaselineEpoch); 0 = no-op,
        // so this is byte-identical to the plain fold until the user taps Recalibrate, at which point the
        // whole Charge build-up (HRV + resting HR + resp + skin) re-anchors together.
        let recoveryEpoch = Baselines.recoveryBaselineEpoch()
        let hrvDayKeys = histHrvByDay.keys.sorted()                         // chronological "yyyy-MM-dd"
        let hrvSeq = hrvDayKeys.map { histHrvByDay[$0]! }                   // chronological [Double?]
        let rhrDayKeys = histRhrByDay.keys.sorted()
        let rhrSeq = rhrDayKeys.map { histRhrByDay[$0]! }
        let respDayKeys = histRespByDay.keys.sorted()
        let respSeq = respDayKeys.map { histRespByDay[$0]! }
        // Skin-temp baseline is on-device-only (imported rows carry skinTempDevC, not the raw mean),
        // so fold purely over the pass-1 nightly means in chronological order.
        let skinDayKeys = nightlySkinByDay.keys.sorted()
        let skinSeq = skinDayKeys.map { nightlySkinByDay[$0]! }
        // Resp baseline gated on `usable`: RecoveryScorer includes the resp term whenever a
        // baseline object is present , a CALIBRATING (<4-night) baseline would let one noisy
        // RSA night move recovery (mirrors the skin-temp use-site gate; honest cold-start).
        // The respiration baseline is scoped to the CURRENT device era. `deviceEraEpoch` returns 0.0 for a
        // single-brand history — every WHOOP-origin id (import, strap, the "-noop" computed sibling, the
        // Apple/HC riders) buckets to one brand — so a WHOOP-only user folds byte-identically to before;
        // only a history that actually crosses brands is truncated. `max` with the manual Recalibrate
        // epoch keeps whichever cut is LATER, since both mean "ignore nights before this".
        // KNOWN GAP, and pre-existing: the bucket is per BRAND, so it does not separate an imported WHOOP
        // vendor rate from NOOP's own RSA estimate on WHOOP nights — two methods that were already pooled
        // before this change and still are. #459's primitive is likewise still unwired for the HRV and
        // resting-HR baselines it was written for; that is #459's own scope, not this change's.
        let respEraEpoch = Baselines.deviceEraEpoch(respDayKeys.map { (day: $0, sourceId: respSourceByDay[$0] ?? deviceId) })
        // Publish the device-era cut so the Charge breakdown (`ChargeBreakdownWiring`), which rebuilds the
        // respiration baseline outside this pass, cuts at the SAME day. 0 = single-brand history (no cut).
        // Not from a HISTORICAL chunk: its window may not reach the current device era at all.
        if !partial { UserDefaults.standard.set(respEraEpoch, forKey: ChargeBreakdownWiring.respEraEpochKey) }
        let respEpoch = max(recoveryEpoch, respEraEpoch)
        // #1614: the per-night HRV fold, traced. HRV ONLY, deliberately: it is Charge's dominant driver
        // and the one whose spread the score divides by, so tracing all four baselines would quadruple
        // the log for the three that are not the question being asked. Capped at the last 14 nights,
        // which is enough to see whether the spread is lifting without an established user's history
        // burying the rest of the export. The whole history is still folded, so the state is unchanged
        // and the trace cannot describe a baseline the scorer is not using.
        //
        // The epoch is read ONCE, here, and handed to BOTH folds. Baselines+Trace is deliberately pure so
        // it cannot read the pref itself, and letting the scored fold take its UserDefaults default while
        // the trace read its own copy would leave a window - however small - where a diagnostic describes
        // a fold the score did not perform. Passing it explicitly below is byte-identical to that default.
        let hrvEpoch = Baselines.hrvBaselineEpoch()
        if TestCentre.active(.recovery) {
            let traced = Baselines.foldHistoryTrace(hrvSeq, dayKeys: hrvDayKeys, cfg: hrvCfg,
                                                    metric: "hrv",
                                                    baselineEpoch: hrvEpoch,
                                                    tail: 14)
            for line in traced.lines { diagnosticSink?(line, .recovery) }
        }
        // F3: POINT-IN-TIME baselines for pass 2. `baselines2` is the state after the NEWEST night; scoring
        // every day in the window against it let a day's Charge (and skin-temp deviation) be measured
        // against a baseline that already contained its OWN night and every LATER one, so a stored past
        // score shifted each time a new night arrived. Each scored day D now gets the state after night
        // D−1 — same folds, same epochs, same `usable` gates, still one ordered pass per metric — and a
        // past day's stored Charge no longer depends on anything dated on or after it. An epoch (a manual
        // Recalibrate, or the respiration device-era cut) starts a fresh build-up only for the days ON or
        // AFTER it; a day before the epoch keeps the as-of baseline it had under the pre-epoch history.
        let scoredDayKeys = scoredNights.map { $0.daily.day }
        // PERF: every fold below is pure and walks the whole nightly history (an epoch adds a date parse per
        // night), ten of them per pass, so the set runs off the main actor in one hop. Same sequences, same
        // epochs (all read above, on the main actor), same order.
        let (baselines2, hrvAsOf, hrvLnAsOf, rhrAsOf, respAsOf, skinAsOf):
            (AnalyticsEngine.ProfileBaselines, [String: BaselineState], [String: BaselineState],
             [String: BaselineState], [String: BaselineState], [String: BaselineState]) = await Task.detached(priority: .utility) {
            let respFold = Baselines.foldHistory(respSeq, dayKeys: respDayKeys, cfg: respCfg,
                                                 baselineEpoch: respEpoch)
            // Skin-temp gated the same way for consistency: its only use-site re-checks `.usable`
            // (AnalyticsEngine's skinTempDevC guard) so this is belt-and-suspenders, but it stops a
            // future use-site from trusting a CALIBRATING baseline. (PR #97 review.)
            let skinFold = Baselines.foldHistory(skinSeq, dayKeys: skinDayKeys, cfg: skinCfg, baselineEpoch: recoveryEpoch)
            // E6: the EXACT ln(RMSSD) baseline Charge's HRV term reads — the same nightly history and the same
            // epoch as the ms fold, folded over ln values with `Baselines.hrvLnCfg`. Stored HRV and every other
            // consumer of the ms baseline are untouched.
            let hrvLnSeq = Baselines.lnHRV(hrvSeq)
            let latest = AnalyticsEngine.ProfileBaselines(
                // HRV honours noop.hrvBaselineEpoch; rhr/resp/skin honour noop.recoveryBaselineEpoch via their
                // parallel day keys, so the manual Recalibrate restarts the whole Charge build-up together.
                hrv: Baselines.foldHistory(hrvSeq, dayKeys: hrvDayKeys, cfg: hrvCfg, baselineEpoch: hrvEpoch),
                restingHR: Baselines.foldHistory(rhrSeq, dayKeys: rhrDayKeys, cfg: rhrCfg, baselineEpoch: recoveryEpoch),
                resp: respFold.usable ? respFold : nil,
                skinTemp: skinFold.usable ? skinFold : nil,
                hrvLn: Baselines.foldHistory(hrvLnSeq, dayKeys: hrvDayKeys, cfg: Baselines.hrvLnCfg,
                                             baselineEpoch: hrvEpoch))
            let hrvAt = Baselines.foldHistoryAsOf(hrvSeq, dayKeys: hrvDayKeys, cfg: hrvCfg,
                                                  baselineEpoch: hrvEpoch, asOf: scoredDayKeys)
            let hrvLnAt = Baselines.foldHistoryAsOf(hrvLnSeq, dayKeys: hrvDayKeys, cfg: Baselines.hrvLnCfg,
                                                    baselineEpoch: hrvEpoch, asOf: scoredDayKeys)
            let rhrAt = Baselines.foldHistoryAsOf(rhrSeq, dayKeys: rhrDayKeys, cfg: rhrCfg,
                                                  baselineEpoch: recoveryEpoch, asOf: scoredDayKeys)
            let respAt = Baselines.foldHistoryAsOf(respSeq, dayKeys: respDayKeys, cfg: respCfg,
                                                   baselineEpoch: respEpoch,
                                                   asOf: scoredDayKeys)
            let skinAt = Baselines.foldHistoryAsOf(skinSeq, dayKeys: skinDayKeys, cfg: skinCfg,
                                                   baselineEpoch: recoveryEpoch, asOf: scoredDayKeys)
            return (latest, hrvAt, hrvLnAt, rhrAt, respAt, skinAt)
        }.value
        func baselinesAsOf(_ day: String) -> AnalyticsEngine.ProfileBaselines {
            let resp = respAsOf[day]
            let skin = skinAsOf[day]
            return AnalyticsEngine.ProfileBaselines(
                hrv: hrvAsOf[day] ?? baselines2.hrv,
                restingHR: rhrAsOf[day] ?? baselines2.restingHR,
                resp: (resp?.usable ?? false) ? resp : nil,
                skinTemp: (skin?.usable ?? false) ? skin : nil,
                hrvLn: hrvLnAsOf[day] ?? baselines2.hrvLn)
        }

        // Real (non-detected) workouts in the scored window, used to de-duplicate detected bouts so a
        // user who BOTH has real sessions AND wears the strap doesn't see the same session twice (the
        // per-day merge precedence does not cover the workout table). This covers BOTH directions of
        // the cross-source duplicate (#107): the strap source carries imported WHOOP rows AND manual /
        // re-labelled rows (both written under `deviceId`), and apple-health carries Health imports ,
        // a detected bout overlapping ANY of them is skipped below. Port of the Android dedup block.
        // (`computedId` is bound once above, before the off-actor scan loop.)
        // (`realWorkouts` is read BEFORE the scan loop, where it also feeds the day Effort's zone-1 gate.)

        markPostLoopPhase("baselines")
        // ── Pass 2: re-score ONLY recovery against the now-seeded baseline (cheap, baseline-dependent);
        // every other field was computed once in pass 1. Recovery stays nil until the HRV baseline is
        // usable (≥ minNightsSeed valid nights) , honest cold-start, via RecoveryScorer's usable gate.
        var out: [Computed] = []
        var dailies: [DailyMetric] = []
        var cachedSleep: [CachedSleepSession] = []
        var workoutRows: [WorkoutRow] = []
        // #510: backfilled fields for a REAL (non-detected) row a dropped bout collided with, grouped by
        // the deviceId it must be upserted under (see the collision branch below) — never mixed into
        // `workoutRows`, which is always written under `computedId`.
        var backfilledByDevice: [String: [WorkoutRow]] = [:]
        // Rest composite (0–100) per computed night, persisted as the `sleep_performance` metric
        // series so the dashboard's Rest score reflects the new composite, not raw efficiency.
        var restPoints: [MetricPoint] = []
        // User-corrected sleep windows override the detected sleep when scoring a day's sleep aggregates,
        // so Rest + recovery honor the edit , not just the Sleep tab's session view. An edited block
        // substitutes its detected twin (matched by the stable detected startTs) before totals recompute.
        // Scope (#318): this only covers the COMPUTED ("-noop") source , the days noop scores itself. An
        // edit to an IMPORTED (WHOOP-export) night updates the displayed session, but its dashboard
        // recovery/performance come verbatim from the export and are NOT recomputed here (we don't
        // reproduce WHOOP's cloud scoring). That's an accepted limitation, documented on the PR.
        // The nights edited before their raw streams synced were healed before pass 1 (`healedEdits`). Read
        // again here, so a correction made while this pass was running is not written over.
        let editedRows = await repo.editedSleepRows(from: windowStart, to: now)
        var cycleCandidates: [(owner: String, priority: Int)] = regDevices
            .map { device in
                let priority: Int
                if device.id == regActiveId { priority = 0 }
                else if device.status == .archived { priority = 4 }
                else if device.sourceKind == .activityFile { priority = 3 }
                else if device.isImportSource { priority = 2 }
                else { priority = 1 }
                return (device.id, priority)
            }
        if !cycleCandidates.contains(where: { $0.owner == regActiveId }) {
            cycleCandidates.append((regActiveId, 0))
        }
        let physiologyOwners = ([regActiveId] + regDevices.filter {
            $0.brand.caseInsensitiveCompare("WHOOP") == .orderedSame
        }.map(\.id) + [Repository.whoopSource]).reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        // Anchored at `asOf` for a historical chunk (nil — now — for a normal pass, as before). Counting
        // back from NOW handed an old chunk only today's workouts, none of which fall in its days, so the
        // zone-1 motion gate and the rest of the day-cycle phase saw no workouts on re-scored history.
        let cycleWorkouts = await repo.workoutRows(days: maxDays + 2, asOf: asOf)
        let physiologicalSteps = await DayCycleIntelligenceIntegration.compute(
            nights: scoredNights.map { night in
                DayCycleIntelligenceIntegration.Night(
                    daily: night.daily,
                    sleeps: night.cachedSleep,
                    workouts: night.workouts,
                    owner: resolvedScoreOwnerByDay[night.daily.day] ?? regActiveId,
                    wakingRestingHr: wakingRhrUsedByDay[night.daily.day])
            },
            editedRows: editedRows,
            store: store,
            candidates: cycleCandidates,
            physiologyOwners: physiologyOwners,
            workouts: cycleWorkouts,
            windowStart: windowStart,
            now: now,
            offsetSec: tzOffset,
            habitualMidsleepSec: habitualMidsleepSec,
            ticksPerStep: up.stepTicksPerStep,
            mode: dayCycleMode,
            // Its own cache for few days: the shared one is pruned to the window it is given.
            cache: recentOnly ? DayCycleIntelligenceIntegration.Cache() : dayCycleCache,
            profile: up,
            maxHROverride: maxHR,
            effortMethod: effortMethodGlobal,
            trace: stepsTraceActive ? { self.diagnosticSink?($0, .steps) } : nil)
        // #299: `editsByStart` is now built PER DAY inside the scoring loop (scoped to the day each edit
        // belongs to), NOT window-wide here. sleepEditedDaily folds any edited row that isn't a twin of THIS
        // day's detected sessions in as a "manual" block, so a window-wide edit set let ONE user edit /
        // hand-logged nap substitute its total onto EVERY night in the window (incl. no-sleep nights) —
        // pinning totalSleepMin to a constant. See the loop below.

        // Provenance sets for the honest By-Day badge + the per-day diagnostic source token. `hist` is the
        // imported daily rows under `deviceId` (the WHOLE imported history, read above for the baseline) ,
        // a non-nil row means a WHOOP export covers that day and WINS the dashboard merge over our computed
        // row (Repository.mergeDaily: imports win field-by-field). Apple-Health daily rows are the same for
        // the Apple brand. Both are key-presence sets only (no values leave), so the lookup is O(1) per day
        // and nothing about the imported numbers is exposed. WHOOP wins over Apple, matching the merge's
        // source priority (whoopImport 0 < appleHealth 2 in DailyMetricSource.vitalPriority).
        let importedWhoopDays = Set(hist.map { $0.day })
        // The WHOLE apple-health daily history, chronological. Used both as a key-presence set for the
        // By-Day badge AND as the SDNN+RHR input for the Apple-Watch recovery fold below (a watch-only user
        // has these daily aggregates but no raw stream, so the raw-HR scoring loop never touched them).
        let appleRows = ((try? await store.dailyMetrics(deviceId: Repository.appleHealthSource,
                                                        from: "0000-01-01", to: "9999-12-31")) ?? [])
            .sorted { $0.day < $1.day }
        let appleHealthDays = Set(appleRows.map { $0.day })

        // Recovery (Charge) test mode (Group G): read the zero-cost gate ONCE here (a single Bool) before
        // the scoring loop. When false (the default), no Charge term-breakdown trace is built and the score
        // path is byte-identical. When true, each scored night emits its Charge breakdown tagged `.recovery`
        // via `recoveryTrace`, which returns the SAME score `recomputeRecovery` computes (it reuses
        // RecoveryScorer.recovery verbatim), so the headline Charge number is unaffected.
        let recoveryTraceActive = TestCentre.active(.recovery)
        // CAPTURE-B (#814/#799): the universal dayOwner line rides every export, so its gate is "ANY mode
        // active" (TestCentre.active(.universal) == anyActive). Read once here, like the other gates.
        let universalTraceActive = TestCentre.active(.universal)
        // Workouts & GPS test mode (#975): read the zero-cost gate ONCE before the scoring loop so the
        // detected-bout persist/drop decision can emit ONE `.workouts` line per derived bout. Without this
        // the auto path produced NO trace at all (the "mode was on but produced NO trace" report), so an
        // "auto workout appeared then vanished" could not be explained from an export. Diagnostic only.
        let workoutsTraceActive = TestCentre.active(.workouts)
        // F6: the window's end keys come from the same per-day scan the scoring loop walked.
        let oldestDay = scanDays.last.map { AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970),
                                                                      offsetSec: $0.utcOffsetSeconds) }
            ?? AnalyticsEngine.dayString(oldestScanStart, offsetSec: tzOffset)
        let newestDay = scanDays.first.map { AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970),
                                                                       offsetSec: $0.utcOffsetSeconds) }
            ?? AnalyticsEngine.dayString(nowLocalMidnight, offsetSec: tzOffset)
        let strictCanonicalAlias = (try? await store.isWhoop5RRSource(deviceId: regActiveId)) ?? true
        let legacySnapshots = await Self.legacyScoreSnapshots(
            store: store, computedId: computedId, from: oldestDay, to: newestDay,
            fresh: scoredNights.map { $0.daily }, ownerByDay: resolvedScoreOwnerByDay,
            nowLocalMidnight: nowLocalMidnight, now: now, scanDays: scanDays,
            strictCanonicalAlias: strictCanonicalAlias)
        // SLEEP DEBT per night (owner, 2026-12): a short night raises the next night's need. Read from the
        // nights scored now, then the banked computed rows, then a WHOOP import, for the nights before them.
        var sleptHoursByDay: [String: Double] = [:]
        for row in hist { if let m = row.totalSleepMin, m > 0 { sleptHoursByDay[row.day] = m / 60 } }
        let bankedComputed = (try? await store.dailyMetrics(deviceId: computedId, from: "0000-01-01",
                                                            to: newestDay)) ?? []
        for row in bankedComputed { if let m = row.totalSleepMin, m > 0 { sleptHoursByDay[row.day] = m / 60 } }
        for night in scoredNights {
            if let m = night.daily.totalSleepMin, m > 0 { sleptHoursByDay[night.daily.day] = m / 60 }
        }
        let restDebt = AnalyticsEngine.Rest.debtHoursByDay(sleptHoursByDay: sleptHoursByDay,
                                                           baseNeedHours: sleepNeedHours)
        if !historical { AnalyticsEngine.Rest.recordEngineDebt(restDebt) }
        /// The need a night's Rest and Charge are scored against: the personal need plus its debt.
        func restNeed(_ day: String) -> Double { sleepNeedHours + (restDebt[day] ?? 0) }
        var appliedLegacySnapshots: [String: LegacyScoreSnapshot] = [:]
        for night in scoredNights {
            // #299: scope the edits to THIS day before folding. A userEdited row / hand-logged nap belongs
            // to exactly ONE day — the day its night ENDS on, matching the daily's end-day bucket. `endTs`
            // is stable under a bedtime edit (only the onset/`startTsAdjusted` moves), so end-day is the
            // right key. Filtering here keeps a single-night edit overriding only its OWN night instead of
            // every night. `effectiveStartTs` (the #318 user-corrected onset) is preserved on the row.
            let dayEditedRows = Self.editedRowsForDay(editedRows, day: night.daily.day, tzOffsetSeconds: tzOffset)
            let editsByStart = Dictionary(dayEditedRows.map { ($0.startTs, $0) }, uniquingKeysWith: { a, _ in a })
            var daily = sleepEditedDaily(night.daily, detected: night.cachedSleep, editsByStart: editsByStart,
                                         habitualMidsleepSec: habitualMidsleepSec)
            daily = DayCycleIntelligenceIntegration.applying(physiologicalSteps, to: daily)
            // F3: this day's baseline as it stood after the PREVIOUS night, never one that already holds
            // this night or a later one. F4: the pass's personal Rest need/regularity, as in pass 1.
            let dayBaselines = baselinesAsOf(daily.day)
            daily = Self.recomputeRecoveryDaily(daily, nightlySkinTempC: night.nightlySkin,
                                               baselines: dayBaselines,
                                               needHours: restNeed(daily.day), consistency: sleepConsistency)
            let recovery = daily.recovery
            let skinDev = daily.skinTempDevC
            // Charge term-breakdown trace (Group G): only when the Recovery test mode is on. Emits which
            // term moved Charge and which was nil and forced the renorm, tagged `.recovery`. The trace's
            // score is RecoveryScorer.recovery verbatim, so the `recovery` written above is unchanged.
            if recoveryTraceActive {
                for line in recoveryTraceLines(daily, dayBaselines, needHours: restNeed(daily.day),
                                               consistency: sleepConsistency) {
                    diagnosticSink?(line, .recovery)
                }
            }
            let source = DaySource.classify(day: daily.day, importedWhoopDays: importedWhoopDays,
                                            appleHealthDays: appleHealthDays)
            // SHARED CONTRACT enrichment: the ordered Charge driver list + the relative skin-temp marker,
            // built from the SAME inputs `recomputeRecovery` reads so the rows can never disagree with the
            // headline. Both are empty/nil pre-baseline (cold-start), matching the score's own null-honesty.
            let drivers = recomputeChargeDrivers(daily, dayBaselines, needHours: restNeed(daily.day),
                                                 consistency: sleepConsistency)
            let skinRel = RecoveryScorer.skinTempRelative(deviationC: skinDev)
            // Honest per-day Charge confidence (A3): the strap night reads `.solid`/`.building`/`.calibrating`
            // off the HRV baseline state rather than a blanket `.solid`, so a thin/provisional baseline shows
            // EST. not REL. Pure presentation upstream of the UI; the score itself is unchanged.
            // …and, since a Charge is read off ONE night's HRV and resting HR, off how much of that night
            // was ever persisted: a two-hour sync cannot back a SOLID Charge however trusted the baseline
            // is. An unmeasured day (no entry) passes nil and the guard fails open.
            let chargeConf = ScoreConfidence.charge(recovery: recovery, hrvBaseline: dayBaselines.hrv,
                                                    nightCoverage: nightCoverageByDay[daily.day])
            if var tiers = scoreConfidenceByDay[daily.day] {
                tiers.charge = chargeConf
                scoreConfidenceByDay[daily.day] = tiers
            }
            out.append(Computed(day: daily.day, recovery: recovery, strain: daily.strain,
                                sleepMin: daily.totalSleepMin, hrv: daily.avgHrv,
                                rhr: daily.restingHr, source: source, confidence: chargeConf,
                                drivers: drivers, skinTempRel: skinRel))
            // ── Per-day scoring diagnostic (Sleep overhaul §2.5) ─────────────────────────────────────
            // ONE concise, privacy-safe line per scored day into the shareable strap log: the day key, the
            // FINAL computed total-sleep minutes (after any edit substitution), how many sleep blocks the
            // detector matched on the day, and the provenance of the dashboard headline. Counts + a rounded
            // minute only , no HR/HRV/timestamps , so the next report ships PROOF of what was computed per
            // day (the project's log-failures-not-successes blind spot) and lets us settle the "Rest repeats
            // across days" question with data rather than a guess. Gated by the existing strap-log export.
            let tsmLog = daily.totalSleepMin.map { String(Int($0.rounded())) } ?? "nil"
            // #386: the banked stage split + efficiency ride beside the rollup, so a "homepage disagrees
            // with the Sleep tab" report is self-diagnosing from the export alone — totalSleepMin vs the
            // deep+rem+light sum is the identity both screens must agree on, now verifiable per pass, per
            // day, without screenshots. Rounded minutes only (same privacy class as the rest of the line);
            // stages=nil when the day has no banked stage split (an unstaged or imported-total-only day).
            let effLog = daily.efficiency.map { String(format: "%.2f", $0) } ?? "nil"
            diagnosticSink?("sleep day=\(daily.day) totalSleepMin=\(tsmLog) "
                            + "stages=\(Self.sleepStagesLogToken(deep: daily.deepMin, rem: daily.remMin, light: daily.lightMin)) "
                            + "eff=\(effLog) "
                            + "matched=\(night.cachedSleep.count) source=\(source.logToken)", nil)
            // #674/#1244: flag a COMPUTED day carrying a sleep total with NO matched session — the folded
            // edited/hand-logged block on a day the detector staged nothing (see sleepDivergenceLogLine).
            // Scoped to computed days: an imported-total-only day legitimately has a total without our
            // sessions, so it is NOT a divergence.
            let dayImported = importedWhoopDays.contains(daily.day) || appleHealthDays.contains(daily.day)
            if !dayImported, let tsm = daily.totalSleepMin, night.cachedSleep.isEmpty {
                diagnosticSink?(Self.sleepDivergenceLogLine(day: daily.day,
                                                            totalSleepMin: Int(tsm.rounded()),
                                                            editFold: dayEditedRows.count), nil)
            }
            // #195: one always-on line per scored night with the computed HRV value + the window it used,
            // so an "HRV reads high / deep-sleep window not changing" report is self-diagnosing straight
            // from the strap log — the whole-night vs deep-sleep value, and `avgHrv=nil window=deep` when a
            // deep-window night has no detected deep sleep — without needing the HRV & Autonomic test mode.
            // Counts-only (a rounded ms + the window), PII-free; byte-identical to the Kotlin line.
            let hrvLog = daily.avgHrv.map { String(format: "%.1f", $0) } ?? "nil"
            diagnosticSink?("hrv day=\(daily.day) window=\(deepHrvWindow ? "deep" : "whole") avgHrv=\(hrvLog)", nil)
            // #195: the whole-night HRV cleaning summary built in loop 1 (rmssd vs sdnn / cleaning counts).
            // #1008: on an over-count night this carries a second `hrv rrsample …` line, \n-joined at the
            // build site; split it back into one diagnosticSink call per line so each is its own log line.
            if let hrvDiagLine = night.hrvDiag {
                for line in hrvDiagLine.split(separator: "\n", omittingEmptySubsequences: true) {
                    diagnosticSink?(String(line), nil)
                }
            }
            // ── CAPTURE-B: universal dayOwner self-diagnostic (#814/#799) ────────────────────────────────
            // ONE line per scored day, tagged `.universal` so it rides EVERY Test Centre export regardless
            // of which mode is on. It pins down the read/write split #814 is about: `readId` is the owner
            // this day was actually read+scored from, `writeActiveId` is the registry's active id the
            // Collector writes raw under; when they DIVERGE on a day with HR rows, the dashboard and the
            // strap are reading two different namespaces. `hrRows` is the owner's HR-row count for the night
            // window; `provenance` says what backed the day (strap-measured vs a WHOOP/Apple import).
            // Counts + ids only (ids are local "my-whoop"/"whoop-…"/import tokens, no PII; LiveState also
            // scrubs). Verbatim format so the export parser reads it.
            // Gated on `.universal` (== any Test Centre mode active) so it rides every export but stays OFF
            // the strap log in normal use, matching the sleep/recovery/steps emitters' call-site gate. The
            // gate is one UserDefaults bool; the line is only built when it passes.
            if universalTraceActive {
                let owned = readOwnerByDay[daily.day]
                diagnosticSink?(Self.dayOwnerLine(
                    day: daily.day, readId: owned?.owner ?? regActiveId, writeActiveId: regActiveId,
                    hrRows: owned?.hrRows ?? 0, importedWhoop: importedWhoopDays.contains(daily.day),
                    importedApple: appleHealthDays.contains(daily.day)), .universal)
            }
            // Persist the ABSOLUTE beside the deviation derived from it (#1636). Same value, same pass,
            // same `night.nightlySkin` the line above takes the deviation from — so the two can never
            // describe different nights, and no second derivation exists to drift.
            dailies.append(daily)
            // F4: the persisted Rest uses the pass's personal need/regularity — the same pair pass 1 and the
            // Charge term above scored with — not the 8 h / neutral-0.5 defaults.
            if let rest = AnalyticsEngine.Rest.composite(daily: daily, needHours: restNeed(daily.day),
                                                         consistency: sleepConsistency) {
                restPoints.append(MetricPoint(day: daily.day, key: "sleep_performance", value: rest))
            }
            // The Rest composite's own inputs (hours vs needed, the need, regularity, restorative/deep
            // share), with the SAME need/regularity just scored, so Explore can chart what moved Rest.
            // New keys only: every existing point above/below is written exactly as before.
            restPoints.append(contentsOf: AnalyticsEngine.Rest.componentPoints(
                daily: daily, needHours: restNeed(daily.day), consistency: sleepConsistency))
            if let onset = physiologicalSteps.onsetByWakeDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day,
                                              key: DayCycleIntelligenceIntegration.onsetKey,
                                              value: Double(onset)))
            }
            // #103: persist the SpO₂ candidate @82 nightly mean to metricSeries as "spo2_candidate" so the
            // Blood Oxygen tile can surface it as a "strap estimate (unverified)" fallback when the toggle
            // is ON. Written under the "-noop" computed device ID, never to `spo2Pct` — the candidate has
            // split cross-device evidence and stays behind the experimental display toggle.
            if let cand = spo2CandidateByDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day, key: "spo2_candidate", value: Double(cand)))
            }
            // #1118: persist the HRV over-count flag (1/0) so the HRV card can mark an over-counted 4.0
            // night's reading "unverified" until the two-channel de-dup lands. 0 written on a clean night
            // (not just absent) so a night that flips clean on re-score clears its prior flag.
            if let oc = hrvOverCountByDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day, key: "hrv_rr_overcount", value: oc ? 1.0 : 0.0))
            }
            // #1169 shadow metric: the primary-session mean RHR, stored beside the shipped floor
            // (daily.restingHr) under the "-noop" computed ID. Instrumentation only — never shown, never
            // scored — so the mean-vs-floor comparison the issue needs can be evaluated from exports later.
            if let v = primarySessionRHRByDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day, key: "rhr_primary_session", value: v))
            }
            // #1169: its coverage inputs beside the mean — valid-sample count + primary-session duration (s)
            // — so a thin-coverage night can be down-weighted in the later holdout. Raw inputs, not a fraction.
            if let cov = primarySessionRHRCoverageByDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day, key: "rhr_primary_session_valid_samples", value: Double(cov.validSamples)))
                restPoints.append(MetricPoint(day: daily.day, key: "rhr_primary_session_duration_s", value: cov.durationSec))
            }
            // O7: the MEASURED waking resting HR (daytime floor), for VO₂max / Fitness Age / energy. Only a
            // measured value is stored; readers resolve the sleep + offset fallback per day themselves.
            if let v = wakingRhrByDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day, key: WakingRestingHR.metricKey, value: v))
            }
            // O10b: active energy proper (NEAT + exercise above BMR). `activeKcalEst` stays the TOTAL.
            if let v = activeEnergyByDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day, key: "active_energy_kcal_est", value: v))
            }
            // The per-score confidence tiers, persisted BESIDE the scores they qualify. They were computed
            // on every DayResult and read by nothing, so a Charge on a provisional four-night baseline and
            // one on a year of history rendered identically. Written as ordinals into the existing
            // metric_series (no schema change; the upsert REPLACEs per (day, key), so a re-score simply
            // restates the tier — additive and idempotent). Always written, not only when non-solid, so a
            // day that IMPROVES clears its old lower tier instead of keeping it.
            if let tiers = scoreConfidenceByDay[daily.day] {
                restPoints.append(MetricPoint(day: daily.day, key: ScoreConfidence.SeriesKey.charge,
                                              value: tiers.charge.ordinal))
                restPoints.append(MetricPoint(day: daily.day, key: ScoreConfidence.SeriesKey.effort,
                                              value: tiers.effort.ordinal))
                restPoints.append(MetricPoint(day: daily.day, key: ScoreConfidence.SeriesKey.rest,
                                              value: tiers.rest.ordinal))
            }
            cachedSleep.append(contentsOf: night.cachedSleep)
            // Persist the detected workouts the pipeline already computes (previously discarded).
            // Skip any bout overlapping a real imported/manual workout so import+wear users don't
            // double-count. sport = "detected"; energyKcal is the APPROXIMATE Keytel/BMR total.
            // #1545: where the detector lost every candidate workout on this day, emitted BEFORE the
            // per-bout loop so it is present even when that loop runs zero times — which is exactly the
            // report it exists for. The `effort bout` line below explains a bout that exists; a strap log
            // showing 37 days and no workouts at all previously carried nothing to explain the absence.
            if let f = night.detectionFunnel {
                diagnosticSink?(WorkoutDetector.detectionFunnelLine(day: daily.day, funnel: f), nil)
            }
            for s in night.workouts {
                let durMin = max(0, (s.end - s.start) / 60)
                let avgBpm = Int(s.avgHR)
                // #1545: always-on, one line per detected bout naming what this Effort was SCORED AGAINST.
                // A user reporting "my hard session scored 1.7" cannot currently see the HRmax that set the
                // zone boundaries, where it came from, or whether the strap even saw most of the bout — and
                // those three answers separate the three different causes ("the floor is doing its job",
                // "your HRmax is wrong", "the sensor dropped out"). Reversing the arithmetic out of the
                // displayed score is what diagnosing #1545 actually took. Same privacy class as the sibling
                // `sleep day=` line: a day key, a duration, bpm and percentages.
                diagnosticSink?(WorkoutDetector.boutCalibrationLine(
                    day: daily.day, durMin: durMin, hrmax: s.hrmax, hrmaxSource: s.hrmaxSource,
                    avgHRRPct: s.avgHRRPct, hrCoveragePct: s.hrCoveragePct, strain: s.strain), nil)
                // The overlap test is bare time overlap (any source), so a detected bout collapses against a
                // manual session even though their SPORTS differ ("detected" vs the user's sport) , the
                // #975 "two workouts, one vanished" seam. Find the collider so the trace can name its source.
                if let hit = realWorkouts.first(where: { s.start < $0.endTs && $0.startTs < s.end }) {
                    // #510: the detected bout's own avgHR/calories/maxHR/strain come from the SAME
                    // motion+HR trace the detector used to find this activity's actual boundaries —
                    // often a tighter match than the colliding row's own [startTs,endTs] (e.g. a manual
                    // entry typed in afterward, whose guessed boundaries can clip most of the real
                    // HR-rich period and leave the display-time strap-HR fill's raw window read too
                    // thin, silently showing no HR/calories). Same natural key (deviceId, startTs,
                    // sport), so the upsert below updates the existing row in place rather than
                    // duplicating it.
                    let backfilled = WorkoutDetector.backfillWorkout(
                        hit, avgBpm: avgBpm, peakHR: s.peakHR, caloriesKcal: s.caloriesKcal, strain: s.strain)
                    let didBackfill = backfilled != hit
                    if didBackfill {
                        // realWorkouts merges TWO device groups (see above): the strap's own `deviceId`
                        // (imported WHOOP rows AND manual/re-labelled ones) and "apple-health" — the
                        // Swift WorkoutRow carries no deviceId of its own, so route by that same split.
                        let hitDeviceId = hit.source == "apple-health" ? "apple-health" : deviceId
                        backfilledByDevice[hitDeviceId, default: []].append(backfilled)
                    }
                    if workoutsTraceActive {
                        diagnosticSink?(WorkoutsTrace.detectedBoutLine(
                            verdict: didBackfill ? "droppedOverlapBackfilled" : "droppedOverlap",
                            durMin: durMin, avgBpm: avgBpm,
                            overlapSource: WorkoutSource.sourceLabel(hit)), .workouts)
                    }
                    continue
                }
                workoutRows.append(WorkoutRow(startTs: s.start, endTs: s.end,
                                              sport: "detected", source: computedId,
                                              durationS: s.durationS, energyKcal: s.caloriesKcal,
                                              avgHr: avgBpm, maxHr: s.peakHR,
                                              strain: s.strain, distanceM: nil,
                                              zonesJSON: nil, notes: nil, steps: nil))
                if workoutsTraceActive {
                    diagnosticSink?(WorkoutsTrace.detectedBoutLine(
                        verdict: "persisted", durMin: durMin, avgBpm: avgBpm), .workouts)
                }
            }
        }

        markPostLoopPhase("score2")
        // ── Apple-Watch recovery fold (M1 "Watch as a device") ──────────────────────────────────────
        // A watch-only user has apple-health DAILY aggregates (SDNN HRV + resting HR) but no raw stream, so
        // the raw-HR scoring loop above never touched their days and the import left `recovery: nil`. Fill
        // that one gap from the daily aggregate vs the person's own baseline (the cross-lane `WatchRecovery`
        // engine, which mirrors our Charge recovery shape). WHOOP/computed recovery MUST keep winning where
        // both exist, so we skip any day a strap already OWNS: every day the raw-HR loop scored (in `out`,
        // even a cold-start nil-recovery night , that day belongs to the strap, not the watch) plus every
        // WHOOP-imported day (the export carries its own recovery). The result is written back onto the
        // apple-health rows so the source-aware dashboard reads it, and the watch-only days are appended to
        // `out` so the By-Day list shows them with their honest confidence.
        let strapRecoveryDays = Set(out.map { $0.day }).union(importedWhoopDays)
        let watchScored = Self.watchRecoveries(appleRows: appleRows, strapRecoveryDays: strapRecoveryDays)
        // Persist the recovery onto each apple-health row that gained one (nil-recovery days are left as-is,
        // never fabricated). Rebuild the row with the new recovery; every other field is unchanged.
        var appleRecoveryRows: [DailyMetric] = []
        let appleByDay = Dictionary(appleRows.map { ($0.day, $0) }, uniquingKeysWith: { a, _ in a })
        for w in watchScored {
            guard let recovery = w.recovery, let row = appleByDay[w.day] else { continue }
            appleRecoveryRows.append(row.with(recovery: recovery, skinTempDevC: row.skinTempDevC,
                                              skinTempC: row.skinTempC))
            // Surface the watch-only day in the By-Day list with its watch provenance + confidence.
            out.append(Computed(day: w.day, recovery: recovery, strain: row.strain,
                                sleepMin: row.totalSleepMin, hrv: row.avgHrv, rhr: row.restingHr,
                                source: .appleHealth, confidence: w.confidence))
        }
        if !appleRecoveryRows.isEmpty {
            _ = try? await store.upsertDailyMetrics(appleRecoveryRows, deviceId: Repository.appleHealthSource)
        }

        markPostLoopPhase("watchFold")
        // #277 migration: the loop now keys days by the LOCAL calendar day. A prior run (before this
        // fix) wrote the SAME period under UTC-day keys, so without a cleanup an off-by-one UTC row and
        // the new local row would coexist as duplicate days. We reconcile the COMPUTED ("-noop") daily
        // rows across the recompute window [oldest enumerated local day, newest]: UPSERT the freshly
        // local-keyed rows FIRST, then delete only the STALE rows the new run no longer produces.
        //
        // #521: the old order was delete-the-whole-window THEN re-upsert , a non-atomic gap where a
        // concurrent refresh could read `repo.days.count` LOWER (post-delete) then HIGHER (post-upsert),
        // which the Today inbox mistook for new history and announced as "New data added" on a loop. By
        // upserting before deleting, the row count is MONOTONIC (it only grows or holds during a
        // recompute), so recompute churn can never masquerade as growth. Scoped to the computed source
        // only , imported "my-whoop" rows are never touched (a BLE-only WHOOP 4.0 user has no import
        // fallback). Rows older than the window keep their old keys (cosmetic off-by-one, acceptable).
        // yyyy-MM-dd sorts chronologically, so the string range IS a date range.
        // ── Source-only Charge/Rest fold for wearable imports (Oura / Fitbit / Garmin / Health Connect) ──
        // Same honesty gap the watch fold above closes (#823), extended to the other import-only sources: a
        // user who ONLY imports an Oura/Fitbit/Garmin export (or Health Connect) has DAILY aggregates (HRV +
        // resting HR) but no raw HR stream, so the raw-HR loop never scored their days and the import left
        // recovery nil , Today/Recovery show a blank Charge. Score it from the daily aggregate vs the person's
        // own baseline with the SAME `watchRecoveries` engine the apple fold uses (which reuses
        // RecoveryScorer.recovery verbatim), then write the score under the COMPUTED ("-noop") source so it
        // merges onto Today exactly like a live day. The imported daily row keeps its raw values untouched;
        // the computed row carries the NOOP-derived Charge + the Rest composite. HONEST DATA: the engine
        // returns nil + calibrating until the HRV baseline is usable, so an import-only day stays calibrating
        // rather than faking a number. The strap and a real WHOOP/Apple import keep winning , we skip any day
        // already scored this pass (`dailies`) or owned by a WHOOP/Apple import. The window matches the
        // computed reconcile below, so the fold's rows survive the stale-row eviction.
        var importScoredDays = Set(dailies.map { $0.day }).union(importedWhoopDays).union(appleHealthDays)
        for source in Repository.wearableImportSources {
            let rows = ((try? await store.dailyMetrics(deviceId: source, from: oldestDay, to: newestDay)) ?? [])
                .sorted { $0.day < $1.day }
            guard !rows.isEmpty else { continue }
            let byDay = Dictionary(rows.map { ($0.day, $0) }, uniquingKeysWith: { a, _ in a })
            for w in Self.watchRecoveries(appleRows: rows, strapRecoveryDays: importScoredDays) {
                guard let recovery = w.recovery, let row = byDay[w.day] else { continue }
                let scored = row.with(recovery: recovery, skinTempDevC: row.skinTempDevC,
                                      skinTempC: row.skinTempC)
                dailies.append(scored)
                importScoredDays.insert(w.day)
                resolvedScoreOwnerByDay[w.day] = source
                if let rest = AnalyticsEngine.Rest.composite(daily: scored, needHours: restNeed(scored.day),
                                                             consistency: sleepConsistency) {
                    restPoints.append(MetricPoint(day: w.day, key: "sleep_performance", value: rest))
                }
                restPoints.append(contentsOf: AnalyticsEngine.Rest.componentPoints(
                    daily: scored, needHours: restNeed(scored.day), consistency: sleepConsistency))
                out.append(Computed(day: w.day, recovery: recovery, strain: scored.strain,
                                    sleepMin: scored.totalSleepMin, hrv: scored.avgHrv, rhr: scored.restingHr,
                                    source: .computed, confidence: w.confidence))
            }
        }

        // Apply the exact snapshot only after current-score traces and derived series were produced from the
        // current inputs. A legacy snapshot must not masquerade as a value recalculated against today's
        // baselines; it only protects persisted R-R-derived cells from a destructive nil overwrite.
        var persistedDailies = dailies
        for index in persistedDailies.indices {
            let fresh = persistedDailies[index]
            guard let snapshot = legacySnapshots[fresh.day], fresh.avgHrv == nil,
                  (fresh.totalSleepMin ?? 0) > 0 else { continue }
            persistedDailies[index] = fresh.with(avgHrv: snapshot.avgHrv, recovery: snapshot.recovery,
                                                 respRateBpm: snapshot.respRateBpm,
                                                 avgSdnn: snapshot.avgSdnn)
            appliedLegacySnapshots[fresh.day] = snapshot
        }
        for index in out.indices {
            guard let snapshot = appliedLegacySnapshots[out[index].day] else { continue }
            out[index] = out[index].withLegacyScore(hrv: snapshot.avgHrv, recovery: snapshot.recovery)
        }

        // Persist the computed scores under a dedicated "-noop" source so the WHOLE dashboard
        // (Today / Recovery / Strain / Sleep / Trends), not just this screen, reads them. The
        // Repository merges these UNDER any imported "my-whoop" rows, so a real WHOOP import
        // always wins; this only fills the days the strap collected but no import covered.
        // Snapshot the persisted/merged daily history BEFORE the upsert + stale-evict below , the
        // accumulated view the readiness card + dashboard read (incl. IMPORTED Apple Health / Health Connect
        // resting HR, which the engine's computed-only `dailies` never carries). Captured here so the
        // Fitness Age gate can't be undercut by this pass's own scoring/eviction. Windowed to the range.
        let faPriorDaily = await repo.dailyMetrics(fromDay: oldestDay, toDay: newestDay)
        var saved = true

        // Score provenance is metric-specific and lives outside dayOwnership (which remains solely a
        // resolver override). Persist scores + provenance atomically so a failed write can never label an
        // older score with a newer provider. The last row for a duplicate day wins, matching the upsert.
        var provenanceByCell: [String: ScoreInputProvenanceRow] = [:]
        for daily in persistedDailies {
            guard let source = resolvedScoreOwnerByDay[daily.day] else { continue }
            if daily.recovery != nil {
                if let snapshot = appliedLegacySnapshots[daily.day] {
                    if let oldSource = snapshot.recoverySource {
                        provenanceByCell["\(daily.day)\u{1F}recovery"] =
                            ScoreInputProvenanceRow(day: daily.day, key: "recovery", sourceId: oldSource)
                    }
                } else {
                    provenanceByCell["\(daily.day)\u{1F}recovery"] =
                        ScoreInputProvenanceRow(day: daily.day, key: "recovery", sourceId: source)
                }
            }
            if daily.strain != nil {
                provenanceByCell["\(daily.day)\u{1F}strain"] =
                    ScoreInputProvenanceRow(day: daily.day, key: "strain", sourceId: source)
            }
        }
        for point in restPoints {
            guard let source = resolvedScoreOwnerByDay[point.day] else { continue }
            provenanceByCell["\(point.day)\u{1F}\(point.key)"] =
                ScoreInputProvenanceRow(day: point.day, key: point.key, sourceId: source)
        }
        let markerKeys: [String]
        let markerPoints: [SourcedMetricPoint]
        let markerSources: [String]
        switch physiologicalSteps.markerUpdate {
        case .preserve:
            markerKeys = []; markerPoints = []; markerSources = []
        case let .replace(points, sourceIds):
            markerKeys = [DayCycleIntelligenceIntegration.onsetKey]
            markerPoints = points.map {
                SourcedMetricPoint(deviceId: $0.deviceId, point: $0.point)
            }
            markerSources = sourceIds
        }
        do { try await store.persistComputedScores(
            dailyMetrics: persistedDailies,
            metricPoints: restPoints,
            provenance: Array(provenanceByCell.values),
            deviceId: computedId,
            from: oldestDay,
            to: newestDay,
            replaceMetricKeys: markerKeys,
            additionalMetricPoints: markerPoints,
            replaceMetricSourceIds: markerSources
        )
            NightEvidence.saveError = nil
        } catch {
            // It used to be swallowed, and the pass then called itself complete: the scores were gone and
            // nothing would compute them again until new data arrived.
            saved = false
            NightEvidence.saveError = String(describing: error)
            diagnosticSink?("re-score: SAVING THE SCORES FAILED — \(error)", nil)
        }

        // Now evict only the STALE computed rows in the window , those a prior (e.g. UTC-keyed) run left
        // behind that the current local-keyed run no longer produces. Read the window, diff against the
        // keys we just upserted, and delete each leftover day individually (from == to == key). This
        // removes #277's UTC/local duplicates WITHOUT the wide delete-then-reinsert dip. No-op in steady
        // state (the new keys cover the window), so it adds nothing once the migration has settled.
        // #1196: skip stale-eviction on an EMPTY pass so a transient/degenerate empty `dailies` (a read
        // over a still-incomplete raw store during a reconnect/offload storm, or the active strap
        // momentarily resolving to an empty id) never evicts the whole window. In steady state `dailies`
        // covers the window, so eviction runs exactly as before; `persistComputedScores` is guarded the
        // same way, so an empty pass leaves the persisted window untouched. Twin of the Android
        // WhoopDao.replaceComputedScoreWindow empty guard.
        if saved, !persistedDailies.isEmpty {
            let freshKeys = Set(persistedDailies.map { $0.day })
            let existingWindow = (try? await store.dailyMetrics(deviceId: computedId, from: oldestDay, to: newestDay)) ?? []
            for stale in existingWindow where !freshKeys.contains(stale.day) {
                _ = try? await store.deleteDailyMetrics(deviceId: computedId, from: stale.day, to: stale.day)
            }
        }
        markPostLoopPhase("persist")
        // ── Fitness Age (Phase 2) , weekly, keyed to the week's Saturday ────────────────────────────
        // Roll the last 7 computed days into the Nes/HUNT inputs and upsert a weekly Fitness Age (+ an
        // optional VO₂max when a waist is set) under the same "-noop" source. Idempotent on the Saturday
        // key, so the number refines through the week and finalises on Saturday. Engine = FitnessAgeEngine
        // (StrandAnalytics), fully unit-tested; the body term cancels so the headline needs no body metric.
        let fa7 = dailies.sorted { $0.day < $1.day }.suffix(7)
        let faRHRs = fa7.compactMap { $0.restingHr }.map(Double.init)
        // The Fitness Age gate + compute read the PERSISTED/MERGED last-7 days , the SAME history the
        // readiness card + dashboard show , NOT this pass's freshly scored `dailies`. A recompute only
        // re-scores nights whose raw HR still lives in the store, so a nightly wearer whose card reads
        // "7 of 7 nights" could still leave the engine seeing <4 RHR nights on `dailies`, and Fitness Age
        // never computed (Vitality did , it needs only 3 of ANY input, which is why Body Age showed but
        // Fitness Age did not). Kept SEPARATE from `fa7` so Vitality (below), which already computes, is
        // untouched. Gate on the UNION of the pre-rewrite persisted history and THIS pass's fresh scores
        // (by day, fresh wins), so an RHR night counts whether it survives in the store, was just scored,
        // or came from an import. The gate + compute live in `fitnessAgeRows`, shared with the manual
        // "refresh Fitness Age" button so the two can never drift.
        var faGateByDay: [String: DailyMetric] = [:]
        for d in faPriorDaily { faGateByDay[d.day] = d }
        for d in dailies { faGateByDay[d.day] = d }
        let faGate7 = Array(faGateByDay.values.sorted { $0.day < $1.day }.suffix(7))
        let faPts = Self.fitnessAgeRows(
            gateDays: faGate7, age: profile.age, sex: profile.sex, waistCm: profile.waistCm,
            heightCm: profile.heightCm, weightKg: profile.weightKg, computedId: computedId,
            satKey: IntelligenceEngine.saturdayKey(onOrBefore: newestDay),
            wakingRhrByDay: wakingRhrByDay)
            // ONE WRITER for VO₂max: `Repository.bankNoopVo2Max`. This pass's fallback is the rough heart-rate ratio
            // that path refuses, and both used to share one key.
            .filter { $0.key != "vo2max_est" }
        // The weekly figures need the week, not the last two days of it.
        if !recentOnly, !faPts.isEmpty {
            try? await store.persistMetricSeriesWithProvenance(
                points: faPts,
                provenance: Self.vo2MaxProvenance(points: faPts, waistCm: profile.waistCm),
                deviceId: computedId
            )
        }

        // ── Vitality / Body Age (Phase 7) , weekly, keyed to the week's Saturday ────────────────────
        // Roll the last 7 days' wearable signals into the mortality-hazard model and upsert a weekly
        // Vitality (0–100) + Body Age. VitalityEngine gates on ≥3 inputs, so a sparse week writes nothing.
        // (VO₂max is omitted here , fitness is already its own Fitness Age headline; Vitality leans on
        // resting HR, sleep duration + regularity, HRV-vs-age-norm, and steps.)
        let vNights = fa7.compactMap { $0.totalSleepMin }.map { Double($0) / 60.0 }.filter { $0 > 0 }
        let vHRVs = fa7.compactMap { $0.avgHrv }
        let vSteps = fa7.compactMap { $0.steps }.map(Double.init)
        let vInputs = VitalityEngine.Inputs(
            chronoAge: Double(profile.age),
            restingHR: faRHRs.isEmpty ? nil : IntelligenceEngine.medianOf(faRHRs),
            sleepHours: vNights.isEmpty ? nil : vNights.reduce(0, +) / Double(vNights.count),
            sleepConsistency: VitalityEngine.sleepConsistency(nightlyHours: vNights),
            rmssd: vHRVs.isEmpty ? nil : IntelligenceEngine.medianOf(vHRVs),
            rmssdNorm: VitalityEngine.rmssdNorm(forAge: Double(profile.age)),
            steps: vSteps.isEmpty ? nil : vSteps.reduce(0, +) / Double(vSteps.count))
        if !recentOnly, let vRes = VitalityEngine.compute(vInputs) {
            let satKey = IntelligenceEngine.saturdayKey(onOrBefore: newestDay)
            _ = try? await store.upsertMetricSeries([
                MetricPoint(day: satKey, key: "vitality", value: vRes.vitality),
                MetricPoint(day: satKey, key: "body_age", value: vRes.bodyAge),
            ], deviceId: computedId)
        }

        markPostLoopPhase("weekly")
        // ── Steps ESTIMATE (WHOOP 4.0) , DAILY, keyed to each strap-only day ────────────────────────
        // A WHOOP 4.0 sends no step count over BLE, so for days the phone DIDN'T also count steps we
        // estimate them: calibrate the strap's daily MOTION VOLUME against the phone's real step count
        // on the days both exist, then apply that personal coefficient to the strap-only days. Engine =
        // StepsEstimateEngine (StrandAnalytics), fully unit-tested; this block is pure orchestration ,
        // gather points, fit, store under the same "-noop" source, mirror to ProfileStore for the UI.
        //
        // Idempotent: re-upserts the same (computedId, day, "steps_est") rows. Inert until there's a
        // calibration , a single-source / no-phone user sees no estimate until they set a manual `k`.
        //
        // Calibration window: a generous 60 days (not just the 7 the weekly engines use) so enough
        // both-have days accumulate to fit. Reference steps = the apple-health daily `steps` value
        // (the same source the dashboard's `steps` metric reads, Repository.swift). Motion = the
        // [localMidnight, +24h) gravity volume, the same calendar-day window the daily totals use.
        let stepsCalDays = 60
        // F6: per-day local windows (own midnight, own length, own offset), like the scoring loop.
        let stepsScan = Self.localDayScan(now: now, count: stepsCalDays)
        let calOldest = stepsScan.last.map { AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970),
                                                                       offsetSec: $0.utcOffsetSeconds) }
            ?? AnalyticsEngine.dayString(nowLocalMidnight - (stepsCalDays - 1) * 86_400, offsetSec: tzOffset)
        // ── FIX 2 (main-actor jank): hoist the 60-day steps-calibration STORE READS off the main actor ──
        // Same residual stall FIX 1 fixed, smaller scale: this class is `@MainActor`, so each `await store.…`
        // below resumes its continuation ON the main actor , the apple-health read + the per-day
        // owner-resolve/gravity reads add 60+ read-resumes of main-actor contention every analyzeRecent.
        // The reads touch NO `@Published`/`profile`/`registry`-isolated state , only the captured immutable
        // inputs (calOldest/newestDay/nowLocalMidnight/tzOffset/regDevices/regActiveId/the incoming motion
        // cache), the `WhoopStore` actor, the nonisolated `registry`, the nonisolated-static
        // `resolveDayOwner`, and the pure static `StepsEstimateEngine.dayMotionIntensity`. So we hoist the
        // whole gather into ONE `Task.detached(priority:.utility)` whose continuations resume OFF the main
        // actor, returning plain value types only: two `[String: Double]`, the updated
        // `[String: (key: String, motion: Double)]` motion cache, and its log line. All fully Sendable ,
        // tuples of Sendable elements, the same shape the day loop already returns its `dayScanCache` in.
        // The pure `StepsEstimateEngine.calibrate/estimate/status` fit + the `profile.*` assignments stay on
        // the main actor below, consuming those dictionaries. Same per-day inputs (same window, same owner
        // resolution, same `m > 0` / `steps > 0` filters), same outputs , only the executor the reads resume
        // on changes, and — since the motion cache — which days need their gravity read at all. Bind
        // `deviceId` (a MainActor instance `let`) to a local Sendable `String` so the @Sendable detached
        // closure captures the VALUE, never `self`, exactly as FIX 1's `ownerFallbackId`.
        let stepsFallbackId = deviceId
        // O10a: NOOP's own detected sleep over the scan, so each day's motion volume can MASK it (turning
        // over in bed is not steps). The computed "-noop" id is where the scoring pass banks its sessions.
        let stepsSleepId = computedId
        let stepsScanFrom = (stepsScan.last.map { Int($0.start.timeIntervalSince1970) } ?? now) - 86_400
        // Seed the fold cache from storage on the first pass of the process. Without this the sixty-day
        // fold is re-paid in full after every relaunch — the cache's whole win is a repeat, and a relaunch
        // is a repeat the process boundary hid. Nothing pass-global feeds the fold, so a payload written by
        // a previous launch is as good as one written by the previous pass; see `StepsMotionCache`.
        if !stepsMotionCacheLoaded {
            stepsMotionCacheLoaded = true
            if let raw = UserDefaults.standard.string(forKey: Self.stepsMotionCacheDefaultsKey) {
                stepsMotionCache = StepsMotionCache.deserialize(raw)
                // Seed the write guard with what is actually stored. A payload this build renders identically
                // then costs no write at all; one carrying a line we dropped is rewritten clean on this pass.
                stepsMotionCachePersisted = raw
            }
        }
        let inStepsMotionCache = stepsMotionCache
        let (refStepsByDay, motionByDay, updatedStepsMotionCache, stepsMotionLogLine):
            ([String: Double], [String: Double], [String: (key: String, motion: Double)], String) =
            await Task.detached(priority: .utility) {
            // Phone reference steps per day, from the apple-health daily rows (steps > 0 only).
            // #693: read `appleDaily`, NOT `dailyMetrics`. Apple-Health import writes the phone step count into
            // `appleDaily.steps` (Int?), never into a dailyMetric `steps` row , so the old `dailyMetrics` read
            // was always empty and the calibration never advanced past "Need 3 more days" (Android already reads
            // appleDaily here, IntelligenceEngine.kt:676). `store.appleDaily(deviceId:from:to:)` already exists.
            let appleRows = (try? await store.appleDaily(deviceId: Repository.appleHealthSource,
                                                         from: calOldest, to: newestDay)) ?? []
            var refSteps: [String: Double] = [:]
            for r in appleRows { if let s = r.steps, s > 0 { refSteps[r.day] = Double(s) } }
            // Timing-only read: the spans need nothing but the effective onset and the wake.
            let sleepSpans: [(start: Int, end: Int)] =
                ((try? await store.sleepSessionTimings(deviceId: stepsSleepId, from: stepsScanFrom, to: now,
                                                       limit: 4_000)) ?? [])
                .map { (start: $0.effectiveStartTs, end: $0.endTs) }
            // Per-day motion volume over the calibration window, read from the owner-resolved strap streams.
            // (Owner resolution mirrors the scoring loop; one device installs resolve to `deviceId`.)
            //
            // Each day is re-folded only when its own gravity witness moved. The fold is pure over that one
            // stream, so an unchanged witness means an unchanged volume — see `StepsMotionCache`. The
            // fingerprint is a COUNT/MAX aggregate over the same `(deviceId, ts)` index the read walks, so a
            // hit replaces a read capped at 200,000 rows with one that returns a single row.
            var motion: [String: Double] = [:]
            var motionCacheLocal = inStepsMotionCache
            var motionReused = 0
            var motionFolded = 0
            var motionWindow: Set<String> = []
            for dayWindow in stepsScan {
                let dayMid = Int(dayWindow.start.timeIntervalSince1970)
                let dayEnd = Int(dayWindow.nextStart.timeIntervalSince1970) - 1
                let dayKey = AnalyticsEngine.dayString(dayMid, offsetSec: dayWindow.utcOffsetSeconds)
                motionWindow.insert(dayKey)
                let owner = await Self.resolveDayOwner(day: dayKey, from: dayMid, to: dayEnd, store: store,
                                                       devices: regDevices, activeId: regActiveId,
                                                       registry: registry, fallbackDeviceId: stepsFallbackId)
                // A witness that could not be READ is not a witness. `(0, 0)` would be indistinguishable
                // from a genuinely empty day, so a failed aggregate could serve a stale zero for a day that
                // has since gained gravity. On a nil fingerprint the cache is bypassed in both directions:
                // fold fresh, and store nothing under a key that does not describe anything.
                let fp = try? await store.gravityFingerprint(deviceId: owner, from: dayMid, to: dayEnd)
                // O10a: the sleep windows touching this day are part of the fold's input, so of its key.
                let daySleep = sleepSpans.filter { $0.end > dayMid && $0.start <= dayEnd }
                    .sorted { $0.start < $1.start }
                let sleepKey = daySleep.map { "\($0.start)-\($0.end)" }.joined(separator: ",")
                let key = fp.map { StepsMotionCache.cacheKey(owner: owner, gravityCount: $0.count,
                                                             gravityMaxTs: $0.maxTs, sleepKey: sleepKey) }
                let m: Double
                if let key, let cached = motionCacheLocal[dayKey], cached.key == key {
                    m = cached.motion
                    motionReused += 1
                } else {
                    // nil is a FAILED read; `[]` is a day that genuinely banked nothing. The old code
                    // collapsed both to zero, which cost one pass. Caching would make it cost every pass
                    // until that day's gravity happened to change — a transient store error turned into a
                    // stale zero feeding the step estimate for the life of the process.
                    let gravRead = try? await store.gravitySamples(deviceId: owner, from: dayMid, to: dayEnd,
                                                                   limit: 200_000)
                    m = StepsEstimateEngine.dayMotionIntensity(gravRead ?? [], excluding: daySleep)
                    motionFolded += 1
                    // A ZERO fold from a read that SUCCEEDED is cached. Storing only the days that moved
                    // would leave every unworn gap re-reading its whole stream on every pass to rediscover
                    // that it is empty, which is most of the window on the sparse libraries this is worst
                    // for. A zero that only means "we could not look" is not cached.
                    if let key, gravRead != nil { motionCacheLocal[dayKey] = (key: key, motion: m) }
                }
                // Unchanged: only a positive volume becomes a calibration/estimation input. The cache holds
                // the fold, this holds the filter, so `motionByDay` is byte-identical to the old loop's — and
                // `#1816`'s stepsHasBankedMotion, which reads its emptiness, is untouched.
                if m > 0 { motion[dayKey] = m }
            }
            motionCacheLocal = motionCacheLocal.filter { motionWindow.contains($0.key) }
            let motionLog = StepsMotionCache.logLine(reused: motionReused, folded: motionFolded,
                                                     size: motionCacheLocal.count)
            return (refSteps, motion, motionCacheLocal, motionLog)
        }.value
        // A HISTORICAL chunk leaves the cache as it was: pruned to its window, it would throw away the
        // recent days every steady-state pass reuses.
        if !historical {
            stepsMotionCache = updatedStepsMotionCache
            // Write the pruned cache back, only when it moved. `serialize` renders sorted, so a pass that
            // reused every day produces the string already stored and skips the write entirely.
            let stepsMotionPayload = StepsMotionCache.serialize(stepsMotionCache)
            if stepsMotionPayload != stepsMotionCachePersisted {
                stepsMotionCachePersisted = stepsMotionPayload
                UserDefaults.standard.set(stepsMotionPayload, forKey: Self.stepsMotionCacheDefaultsKey)
            }
        }
        diagnosticSink?(stepsMotionLogLine, nil)
        // What the pass spent on its per-day probe queries, beside the `stepsMotion reused=N/M` line above.
        // Together they say whether a warm pass that folded nothing still went into the round trips.
        let probeCounts = StoreProbeRecorder.take()
        diagnosticSink?(StoreProbeTally.logLine([
            (name: "dayOwner", calls: probeCounts.dayOwner.calls, seconds: probeCounts.dayOwner.seconds),
            (name: "ownerHr", calls: probeCounts.ownerHr.calls, seconds: probeCounts.ownerHr.seconds),
            (name: "gravityFp", calls: probeCounts.gravityFp.calls, seconds: probeCounts.gravityFp.seconds),
        ]), nil)
        // #1816: persist whether the strap has banked ANY motion in the calibration scan window, so the
        // Today tile can distinguish "Need N more phone-step days" (motion exists, phone half missing)
        // from "No motion synced yet" (the motion half is the blocker, and no number of phone-step days
        // will move the estimate or the fit). A step estimate is `motion * coefficient`, so with the
        // motion half missing the caption that names only the phone half is a lie — it sent a field
        // reporter to enter Apple Health steps by hand expecting calibration to start, which it cannot.
        profile.stepsHasBankedMotion = !motionByDay.isEmpty
        // Build calibration points only for days with BOTH a motion volume and a real phone step count.
        // O10a: NEVER today. Its motion is a partial day read NOW, its phone total whatever the phone had
        // synced at some OTHER moment — the two describe different spans of the day, so the pair's ratio is
        // noise. Today still gets an estimate below; it just never teaches `k`.
        let stepsTodayKey = stepsScan.first.map {
            AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970), offsetSec: $0.utcOffsetSeconds)
        } ?? AnalyticsEngine.dayString(nowLocalMidnight, offsetSec: tzOffset)
        let calPoints = motionByDay.compactMap { (day, motion) -> StepsEstimateEngine.CalibrationPoint? in
            guard day != stepsTodayKey, let s = refStepsByDay[day] else { return nil }
            return StepsEstimateEngine.CalibrationPoint(motion: motion, steps: s)
        }
        if let cal = StepsEstimateEngine.calibrate(calPoints, manualOverride: profile.stepsManualOverride) {
            // Estimate + upsert for each recent scored day that has motion but NO real phone step count.
            // (Days the phone DID count keep their real value , surfaced directly by the Today tile, not
            // overwritten by an estimate.) This runs AFTER any timestamp-heal upstream, so the motion it
            // reads is the healed-day motion, never pre-heal.
            var estPts: [MetricPoint] = []
            for dm in dailies where refStepsByDay[dm.day] == nil {
                guard let motion = motionByDay[dm.day],
                      let est = StepsEstimateEngine.estimate(motion: motion, calibration: cal) else { continue }
                estPts.append(MetricPoint(day: dm.day, key: "steps_est", value: Double(est)))
            }
            if !estPts.isEmpty { _ = try? await store.upsertMetricSeries(estPts, deviceId: computedId) }
            // Mirror the fit into ProfileStore so the Settings/Steps screen can show + adjust it.
            profile.stepsCalibrationCoefficient = cal.coefficient
            profile.stepsCalibrationSampleDays = cal.sampleDays
            profile.stepsCalibrationConfidence = cal.confidence
            profile.stepsCalibrationManual = cal.manual
        } else {
            // Not yet calibrated (too few overlapping phone-counted days, no manual override). Classify the
            // STATE (#589) and persist the PROGRESS so the Today tile/Settings can say how many more days are
            // needed rather than going silently blank. `status` uses the SAME usable-day filter the fit does.
            // Coefficient stays 0 (the "not calibrated" gate the UI already keys off); sampleDays carries the
            // usable-day count so the message can compute "need N more".
            let stepsStatus = StepsEstimateEngine.status(calPoints, manualOverride: profile.stepsManualOverride)
            if case let .needsMoreDays(have, _) = stepsStatus {
                profile.stepsCalibrationCoefficient = 0
                profile.stepsCalibrationSampleDays = have
                profile.stepsCalibrationConfidence = 0
                profile.stepsCalibrationManual = false
            }
        }

        // Steps test mode: emit the WHOOP-4 motion-volume calibration trace (per-day points + the fitted /
        // manual / withheld calibration state) and a per-day estimate line, tagged `.steps`. Only when the
        // mode is on (the gate was read once before the scan loop), so the default path emits zero `.steps`
        // lines here. The trace reuses StepsEstimateEngine.calibrate/estimate VERBATIM, so it cannot diverge
        // from the coefficient + steps_est just written above.
        if stepsTraceActive {
            for line in StepsEstimateEngine.calibrationTrace(points: calPoints,
                                                             manualOverride: profile.stepsManualOverride) {
                diagnosticSink?(line, .steps)
            }
            if let cal = StepsEstimateEngine.calibrate(calPoints, manualOverride: profile.stepsManualOverride) {
                for dm in dailies where refStepsByDay[dm.day] == nil {
                    guard let motion = motionByDay[dm.day],
                          let est = StepsEstimateEngine.estimate(motion: motion, calibration: cal) else { continue }
                    diagnosticSink?("stepsEst day=\(dm.day) steps=\(est) "
                        + "motion=\((motion * 100).rounded() / 100) (motion-volume estimate)", .steps)
                }
            }
        }

        markPostLoopPhase("steps")
        // Drop any freshly-detected session that overlaps a night the user has already hand-corrected.
        // A detected onset can drift second-to-second as more raw data arrives, so without this the
        // re-detected night would upsert as a SECOND row beside the edited one (different startTs ⇒ no
        // ON CONFLICT match), and mergeDay would DOUBLE-COUNT both into an inflated time-in-bed. The
        // edited row is already stored (preserved by the upsert guard), so we simply don't re-insert its
        // detected twin. Sleep has no delete-reinsert pass (unlike dailyMetric/workout), so this is the
        // idempotency guard for the edited case. (#318)
        let editedWindows = editedRows.map { (start: $0.effectiveStartTs, end: $0.endTs) }
        // #68: also drop any re-detected night the user has DELETED , a dismissedSleep tombstone keeps it
        // from regenerating, mirroring the dismissed-WORKOUT guard above. Overlap (not exact startTs)
        // because a re-detected onset drifts as more raw data arrives. (Android twin: dismissedWindows.)
        let dismissedWindows = repo.dismissedSleepWindows()
        let skipWindows = editedWindows + dismissedWindows
        let cachedSleepKept = cachedSleep.filter { s in
            !skipWindows.contains { s.startTs < $0.end && $0.start < s.endTs }   // time-overlap test
        }
        if !cachedSleepKept.isEmpty { _ = try? await store.upsertSleepSessions(cachedSleepKept, deviceId: computedId) }
        // ── Persist per-epoch motion (H8) beside each kept session's stagesJSON ──────────────────────────
        // The sleepSession rows exist now (just upserted), so the targeted motion UPDATE lands. Persist ONLY
        // for the sessions actually kept (not edited/dismissed), keyed by the detected start `analyzeDay`
        // returned. A session whose gravity wouldn't grid was omitted from the map and is left as NULL , an
        // absent motion series stays absent, never a fabricated zero array.
        // A corrected night's row is not written again, but its movement over the corrected window is.
        let keptStarts = Set(cachedSleepKept.map { $0.startTs }).union(editedRows.map { $0.startTs })
        var motionByStart: [Int: [Double]] = [:]
        for night in scoredNights {
            for (start, motion) in night.sessionMotion where keptStarts.contains(start) {
                motionByStart[start] = motion
            }
        }
        // ── Persist per-epoch BAND sleep_state (#175) beside each kept session's stagesJSON ──────────────
        // This is the source `sessionSleepStateJSON` lacked (v7.7.0 finding: the write path had no producer
        // because the raw stream was dropped at extraction). Now analyzeDay grids the RAW `sleepStateSample`
        // stream per session; persist it here so the NEXT pass's `bandSleepStateSamples` read (the H7 confirm)
        // and the display can see the strap's OWN scored band. ONLY for kept (not edited/dismissed) sessions;
        // a session with no band samples was omitted (no key) and stays NULL — an absent signal stays absent.
        var sleepStateByStart: [Int: [Int]] = [:]
        for night in scoredNights {
            for (start, states) in night.sessionSleepState where keptStarts.contains(start) {
                sleepStateByStart[start] = states
            }
        }
        // PERF: both per-session series in ONE write transaction — the same UPDATEs, motion first then
        // band state, as the two per-row loops issued them, instead of a transaction per row.
        _ = try? await store.persistSessionAux(
            deviceId: computedId,
            motion: motionByStart.map { (sessionStart: $0.key, motionEpochs: $0.value) },
            sleepStates: sleepStateByStart.map { (sessionStart: $0.key, states: $0.value) })
        markPostLoopPhase("sleepWrite")
        // ── Overlap-aware banked-sleep heal (#899) ────────────────────────────────────────────────────
        // An unstable strap clock re-banks the SAME night under a shifted timebase, so successive passes
        // detect it at shifted bounds and the upsert above lands a SECOND row beside the stale one (the
        // (deviceId, startTs) key differs, and sleep has no delete-reinsert reconcile like dailyMetric /
        // workout). Collapse the window's stored sessions with the overlap rule, treating the rows THIS
        // pass just banked as the bank-recency witness (the strap's current timebase), and delete the
        // stale copies. Scoped to sessions whose wake day lies inside the [oldestDay, newestDay] daily
        // reconcile window: exactly the days this pass re-scored/evicted, so a session row is never
        // deleted out from under a daily row the pass did not refresh. Edited rows are never dropped.
        // #1248: heal EVERY device that banks sleep in this window, not just `computedId`. A live source
        // (an Oura ring) banks its OWN hypnogram under its device id; a night re-banked there accumulates
        // overlapping copies the computedId-only heal never saw — and, worse, those un-healed ring rows are
        // re-read as `providedSleep` and re-detected every pass, so one night ballooned to 14 rows / 9
        // "naps". Dedup each device's rows AMONG THEMSELVES and delete stale copies under that SAME id
        // (never across ids, so a survivor is never orphaned under an id the day-owner read skips).
        // `freshStarts` (this pass's computed bank witness) only matches the computedId rows; the others
        // fall back to longest-wins, the read-side dedup's own default. Sorted for a deterministic order.
        let healDeviceIds = Self.healDeviceIds(computedId: computedId, registeredIds: regDevices.map { $0.id })
        // Compact shape of a row for the #1284 heal log — the two measures that adjudicate WHICH copy is
        // fuller (stage-segment count + decoded JSON length), in the SAME format as the dup-gen diagnostic
        // (`dupGenShape`) so the two lines parse identically. Window + shape counts only, never stage content
        // or vitals; the strap log stays local and is shared only when the user exports it (as dup-gen does).
        func sleepShape(_ s: CachedSleepSession) -> String {
            let json = s.stagesJSON ?? ""
            let segs = json.components(separatedBy: "\"stage\"").count - 1
            return "[\(s.startTs) -> \(s.endTs)] min=\((s.endTs - s.effectiveStartTs) / 60) segs=\(segs) json=\(json.utf8.count)"
        }
        var healDropped: [CachedSleepSession] = []
        for healId in healDeviceIds {
            let storedSessions = (try? await store.sleepSessions(deviceId: healId, from: windowStart,
                                                                 to: now, limit: 4000)) ?? []
            let healable = storedSessions.filter {
                // F6: bucket by the offset in effect at the session's own end, not today's.
                (oldestDay...newestDay).contains(AnalyticsEngine.dayString(
                    $0.endTs, offsetSec: TimeZone.current.secondsFromGMT(
                        for: Date(timeIntervalSince1970: TimeInterval($0.endTs)))))
            }
            let sweep = SleepSessionDedup.dedupe(healable, freshStarts: keptStarts)
            // PERF: the stale copies go in ONE write transaction (the same single-row DELETEs, in order).
            _ = try? await store.deleteSleepSessions(deviceId: healId, startTs: sweep.dropped.map { $0.startTs })
            for stale in sweep.dropped {
                // #1284: log which copy was dropped and which survived, so the corpus can confirm the heal
                // keeps the fuller / end-correct row (the survivor the collapse resolved this stale into).
                if let survivor = sweep.kept.first(where: { SleepSessionDedup.isDuplicate($0, stale) }) {
                    diagnosticSink?("Dedup(#1284): dropped \(sleepShape(stale)) kept \(sleepShape(survivor)) - heal", nil)
                }
            }
            healDropped.append(contentsOf: sweep.dropped)
        }
        // #1284: log the sweep ALWAYS, even at zero removals — a heal that collapsed rows was previously
        // silent (the line below only fired on a non-empty drop), so from the strap log alone it was
        // indistinguishable from never having run. Counts only, no PII.
        diagnosticSink?("Dedup(#899): swept \(healDeviceIds.count) device id(s), removed "
            + "\(healDropped.count) overlapping duplicate session(s).", nil)
        if !healDropped.isEmpty {
            diagnosticSink?("Dedup(#899): removed \(healDropped.count) overlapping duplicate sleep "
                + "session(s) re-banked under a shifted strap timebase; re-scoring the affected days.", nil)
            // Re-score against the cleaned store via the existing #899-A re-arm: the days scored THIS
            // pass consumed the read-side deduped view, but that view had no bank-recency witness (the
            // fresh detections weren't banked yet), so its survivor can differ from the heal's. One
            // forced re-pass reconciles them. HARD-BOUNDED: if the re-pass's own heal drops rows
            // again (detection oscillating under its own feedback), it does NOT re-arm a second time,
            // matching the Android one-re-pass bound; the budget restores once a pass heals nothing.
            if !healRearmedThisCycle {
                healRearmedThisCycle = true
                pendingForcedRescore = true
            }
        } else {
            healRearmedThisCycle = false
        }
        // Make re-detection idempotent across runs: clear the prior computed detected workouts in the
        // scored window (a bout's startTs can drift as more HR arrives, which would otherwise orphan
        // stale rows under the (deviceId,startTs,sport) key), then re-insert.
        _ = try? await store.deleteWorkouts(deviceId: computedId, sport: "detected",
                                            from: recentOnly ? oldestScanStart : windowStart, to: now)
        if !workoutRows.isEmpty {
            _ = try? await store.upsertWorkouts(workoutRows, deviceId: computedId)
            await MainActor.run { repo.noteWorkoutsChanged() }
        }
        // #510: write back any real (manual/imported) rows a dropped detected bout backfilled, one
        // upsert per owning deviceId (see the collision branch above for why these can't share the
        // `computedId` batch above).
        for (devId, rows) in backfilledByDevice {
            _ = try? await store.upsertWorkouts(rows, deviceId: devId)
        }

        markPostLoopPhase("sleepHeal")
        // #137: a manually-started workout is scored from sparse live HR at save time , near-zero
        // calories/strain on a 5/MG. Now that offloaded HR may cover the window, re-score the
        // under-sampled ones from that denser data.
        // #950: score the workout against the wearer's MEASURED resting HR, not the hardcoded 60 —
        // the day total above already uses the measured value, and the mismatch is what made a workout's
        // Effort incomparable to its own day's. The most recent scored day that has one is the best
        // available estimate; nil (cold start) keeps the old default. Twin of the Kotlin derivation.
        // FIRST, not last: `out` is NEWEST-FIRST, because the scoring loop counts backwards from today
        // (`for dayWindow in scanDays`, newest first; see `localDayScan`), so out[0] is
        // today and the tail is the oldest day in the window. Taking the last match would have scored
        // today's workout against a resting HR up to `maxDays` old.
        // O7: the WAKING resting HR (sleep + the documented offset), the same the manual save uses.
        // A HISTORICAL chunk skips both: its newest resting HR may be years old (the manual workouts are
        // re-scored by the recent pass that ends the one-shot rescore), and its nights are not the recent
        // ones the screens read `results` for.
        if !partial {
            let measuredResting = WakingRestingHR.fromSleep(out.first(where: { $0.rhr != nil })?.rhr.map(Double.init))
            await rescoreManualWorkouts(store: store, profile: up, restingHR: measuredResting,
                                        effortMethod: effortMethodGlobal)

            results = out
            note = out.isEmpty
                ? "No scored nights yet. Wear the strap with NOOP connected overnight and the engine will score your charge, effort and rest itself, no WHOOP cloud required."
                : nil
        }

        // Reload the dashboard caches so the freshly computed scores show up immediately. A heal-only
        // pass (#899 dedup deleted stale session rows but no daily changed) must refresh too, so the
        // Sleep tab stops showing the removed duplicates right away.
        // A HISTORICAL chunk leaves this to its caller, which reloads once after the last chunk (see
        // `runNightlyMetricsRescoreIfNeeded`) instead of once per chunk.
        if !historical, !dailies.isEmpty || !healDropped.isEmpty { await repo.refresh() }

        markPostLoopPhase("workouts")
        // #836/#sleep-sync: record the complete raw-analysis fingerprint this run scored against, so a later
        // NON-forced tick can short-circuit while it's unchanged. Written ONLY at the end of a completed run (never on an
        // early guard-return), so an interrupted/failed run can't advance the watermark past unscored data.
        if !partial, saved, !wmKey.isEmpty { UserDefaults.standard.set(wmKey, forKey: Self.analyzeWatermarkKey) }
        markPostLoopPhase("tail")
        diagnosticSink?(AnalysisPhaseTally.logLine(scope: "postLoop", postLoopPhases), nil)
        // #1538: clear the started-mark and bank how long a COMPLETED pass costs on this install. The
        // measurement is what lets `RescoreBackgroundPolicy` tell an install that finishes comfortably in a
        // background wake from one that never could, instead of guessing from a constant — the cost varies
        // by more than an order of magnitude with history size.
        let elapsed = Date().timeIntervalSince(reScoreStart)
        let settled = partial
            || RescoreBackgroundScheduler.markRescoreCompleted(seconds: elapsed, owedToken: owedToken)
        diagnosticSink?("re-score: done — scored \(scoredNights.count) night(s) in \(Int(elapsed * 1000)) ms (#1005)", nil)
        // #1681: a pass that completes while leaving the mark SET looks identical in a capture to one that
        // cleared it. Rare-event evidence, so always-on: it costs a line only when it actually happens,
        // and it is exactly what is missing when someone reports the app re-scoring on every launch.
        if !settled {
            diagnosticSink?("re-score: debt NOT settled — a newer re-score was recorded while this pass "
                            + "was running, so the mark stays and another pass will run (#1681)", nil)
        }
        // A historical chunk says nothing about whether the RECENT days are analysed.
        if !partial, saved { Self.noteAnalysisCurrent() }
        if !historical, saved {
            Self.noteLastNightsScored()
            lastNightsKey = wmKey
        }
        return saved
    }

    /// UserDefaults key for the #836 idle-tick gate: the complete raw-analysis fingerprint the last completed
    /// `analyzeRecent` scored against. A non-forced tick whose current fingerprint equals this skips the
    /// 21-day rescore; cleared implicitly by any scoring-stream insert (the fingerprint moves), so it self-heals.
    /// `.3`: a lost "back on the wrist" no longer hides a night, so the recent days are scored once more.
    private static let analyzeWatermarkKey = "noop.analyzeWatermark.3"

    /// CAPTURE-B (#814/#799): build the universal `dayOwner …` self-diagnostic line VERBATIM (the Test
    /// Centre export parser depends on this exact shape). `readId` is the owner this day was read+scored
    /// from; `writeActiveId` is the registry's active id the Collector writes raw under; a DIVERGENCE on a
    /// day with HR rows is the #814 read/write split. `provenance` is `imported:whoop` / `imported:apple`
    /// when an export covers the day, else `measured` when the owner returned HR rows, else `none`. Pure +
    /// nonisolated so it's unit-tested directly and so the format can never silently drift. No PII (the ids
    /// are local "my-whoop" / "whoop-…" / import tokens; LiveState.append also scrubs).
    nonisolated static func dayOwnerLine(day: String, readId: String, writeActiveId: String,
                                         hrRows: Int, importedWhoop: Bool, importedApple: Bool) -> String {
        let provenance: String
        if importedWhoop { provenance = "imported:whoop" }
        else if importedApple { provenance = "imported:apple" }
        else if hrRows > 0 { provenance = "measured" }
        else { provenance = "none" }
        return "dayOwner day=\(day) readId=\(readId) writeActiveId=\(writeActiveId) "
            + "hrRows=\(hrRows) provenance=\(provenance)"
    }

    /// Resolve the SINGLE device that owns `day` (invariant I2), so the day is scored from exactly one
    /// source , never a mix. Builds one `DayOwnerResolver.Candidate` per non-archived device with a
    /// priority (0 = the active strap, 1 = other live straps, 2 = imports; lower wins) and a CHEAP
    /// per-day presence flag (one `LIMIT 1` HR read per device), then applies any locked override from
    /// the dayOwnership table. Returns `deviceId` when the registry yields no owner (no candidate has
    /// data, or it's empty/unreadable) so the legacy single-source path is preserved.
    ///
    /// Single-device install: the only paired row is the seeded active 'my-whoop' (== `fallbackDeviceId`).
    /// Its candidate is priority 0 with `hasData == true` for any day the strap collected HR, so the
    /// resolver returns `fallbackDeviceId` and the caller's reads are byte-identical to the pre-I2 code.
    /// The presence check is the same `LIMIT 1` over the same window the caller already reads.
    ///
    /// `nonisolated static` (FIX 1): the body touches NO `@Published`/instance-isolated state , only the
    /// passed-in `store` actor, the nonisolated `registry` struct, the value params, and `fallbackDeviceId`
    /// (the former `self.deviceId`). Making it `nonisolated` lets the off-main scan loop call it WITHOUT
    /// hopping back to the main actor each iteration, which is the whole point of FIX 1. Logic identical.
    nonisolated static func resolveDayOwner(day: String, from: Int, to: Int, store: WhoopStore,
                                            devices: [PairedDevice], activeId: String,
                                            registry: DeviceRegistryStore,
                                            fallbackDeviceId: String) async -> String {
        // A locked override wins outright and skips the presence checks entirely. Timed because it runs on
        // EVERY call, ahead of any presence probe, and the first cut of this instrumentation counted only
        // the probe: that reported the cheap half of owner resolution while a warm pass still had seconds
        // unaccounted for. See `StoreProbeRecorder`.
        let lockedStarted = DispatchTime.now().uptimeNanoseconds
        let lockedOwner = (try? registry.dayOwner(day))?.deviceId
        StoreProbeRecorder.record(.dayOwner, nanos: DispatchTime.now().uptimeNanoseconds &- lockedStarted)
        if let lockedOwner {
            return lockedOwner
        }
        // No registry rows (shouldn't happen , v15 seeds one , but be safe): keep the legacy id.
        guard !devices.isEmpty else { return fallbackDeviceId }

        let liveDevices = devices.filter { $0.status != .archived }
        // #970: the default single-WHOOP install has exactly one live device that IS the fallback id, so
        // the owner is a foregone conclusion — the resolver returns that id whether or not it has data in
        // this window (active priority 0 -> its id; or no candidate has data -> nil -> fallbackDeviceId,
        // both == fallbackDeviceId here). Skip the per-day LIMIT-1 HR probe in that case (called once per
        // scanned day, so it saves ~maxDays tiny reads per analyzeRecent). Byte-identical to the loop. The
        // guard is deliberately `== fallbackDeviceId`: a lone IMPORT device whose id differs would NOT be
        // byte-identical (no-data -> fallback, not its own id), so it must still take the probe path.
        if liveDevices.count == 1, liveDevices[0].id == fallbackDeviceId {
            return fallbackDeviceId
        }

        // Probe in PRIORITY ORDER and stop at the first candidate that has data.
        //
        // `DayOwnerResolver.resolve` is `candidates.filter(hasData).min(by: priority)`, so the winner is
        // the lowest-priority-number candidate with data, and every probe after it cannot change the
        // answer. Probing them anyway cost a query per candidate per day: on the 60-day steps window with
        // two straps that is 120 per pass, and the active strap usually answers on the first.
        // `DayOwnerResolverEquivalenceTests` pins this against the resolver itself rather than trusting
        // the reasoning, because the two must not be allowed to drift.
        //
        // The probe is a scalar EXISTS now, not a fetched `LIMIT 1` row: the question is one bit, and it
        // used to be answered by materialising a row and an `HRSample` to test an array for emptiness.
        //
        // #137: an activity-file ride ranks BELOW whole-day imports (priority 3 vs 2), so a full-day
        // WHOOP CSV/cloud import keeps ownership of a day it has HR for; the ride only wins a day that
        // nothing else covers (a strap-less day). Kotlin RegistryDayOwnerSource mirrors this ordering.
        let ranked: [(id: String, priority: Int)] = liveDevices.map { d in
            let isImport = d.sourceKind == .cloudImport || d.sourceKind == .fileImport
            let priority: Int
            if d.id == activeId { priority = 0 }
            else if d.sourceKind == .activityFile { priority = 3 }
            else if isImport { priority = 2 }
            else { priority = 1 }
            return (d.id, priority)
        }
        // Sorted on (priority, ORIGINAL INDEX), not priority alone. Swift's `sorted` is not a stable sort
        // by contract, so two candidates sharing a priority — which two non-active straps do, both being
        // priority 1 — could come back in either order and the first-with-data probe would then pick
        // either one. Kotlin's `sortedBy` is stable and its resolver's `minByOrNull` takes the first
        // minimum, so leaving this to the sort would let the platforms disagree on a tie. Carrying the
        // index makes the order total and matches Kotlin exactly.
        .enumerated().sorted { ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset) }
        .map(\.element)
        for c in ranked {
            if (try? await store.hasHrInWindow(deviceId: c.id, from: from, to: to)) == true { return c.id }
        }
        return fallbackDeviceId
    }

    /// The strap family that wrote `owner`'s skin-temp rows (#938), so the nightly funnel converts the raw
    /// register on the right scale. The model-label → family mapping (and the `.whoop5` fallback for
    /// unknowns) lives in `DeviceFamily.forRegistryDevice` (#171, #1086).
    nonisolated static func skinTempFamily(forOwner owner: String, devices: [PairedDevice]) -> DeviceFamily {
        let d = devices.first(where: { $0.id == owner })
        // Non-WHOOP owner (nil) shares the non-4.0 temp scale, so coalesce to `.whoop5` — same conversion
        // as before; the brand-aware resolver just no longer mislabels the owner as a WHOOP (#1086).
        return DeviceFamily.forRegistryDevice(model: d?.model, brand: d?.brand) ?? .whoop5
    }

    /// #1467: the skin-temp "worn" gate's timestamp tolerance for `owner` — 0 (exact match) for a WHOOP
    /// strap, whose HR and skin-temp are one co-sampled 1 Hz stream, so this is byte-identical to before
    /// this change for every WHOOP night. An Oura ring streams the two on independent clocks (dense HR,
    /// ~1/min skin-temp), so an exact-second match only ever caught ~40-55% of real worn samples — every
    /// one of 7 straight real nights landed just under `minSkinTempSamples`, ground-truthed against the
    /// Oura app's own reported skin-temp trend (queue 11b, `worklog/BOARD.md`). Same registry lookup
    /// `skinTempFamily` uses; deliberately its own small helper rather than folding into `DeviceFamily`,
    /// which has no Oura case (#1086) and a tolerance-in-seconds isn't a temperature-scale concern.
    nonisolated static func skinTempWornToleranceSec(forOwner owner: String, devices: [PairedDevice]) -> Int {
        devices.first(where: { $0.id == owner })?.brand == "Oura"
            ? AnalyticsEngine.defaultOuraWornToleranceSec : 0
    }

    /// #137: re-score under-sampled manual workouts. A `manual` workout is scored from the live HR
    /// captured during the session; on a 5/MG that stream is sparse, so calories/strain land near zero.
    /// The strap banks its own HR and offloads it on sync , once that denser HR covers the workout's
    /// window, recompute from it. Conservative + idempotent: only `manual` rows that look under-scored
    /// (negligible calories), and only when the recompute is a genuine improvement , so a well-scored
    /// 4.0 workout is never touched and a still-sparse window is a no-op.
    private func rescoreManualWorkouts(store: WhoopStore, profile up: UserProfile,
                                       restingHR: Double? = nil,
                                       // #1545: the recipe THIS PASS scored its days with, threaded in
                                       // rather than re-read. Re-reading would let a toggle flipped
                                       // mid-pass score a manual workout by one recipe and the day it
                                       // sits in by the other — the exact day-vs-bout contradiction the
                                       // threading exists to prevent. Twin of the Kotlin parameter.
                                       effortMethod: StrainScorer.Method = .edwards) async {
        let now = Int(Date().timeIntervalSince1970)
        let since = now - 14 * 86_400
        guard let rows = try? await store.workouts(deviceId: deviceId, from: since, to: now, limit: 200)
        else { return }
        let hrMax = Double(profile.hrMax)
        var updated: [WorkoutRow] = []
        // A manual row is eligible when it looks under-scored (negligible kcal, #137) OR it's missing
        // strain (the merged-workout case, where kcal is the SUM of inputs so it never looks under-scored
        // yet Effort stays blank forever). `improves` then accepts a strain-only gain for the latter.
        for row in rows where row.source == "manual"
            && (ManualWorkoutRescore.looksUnderScored(currentKcal: row.energyKcal) || row.strain == nil) {
            guard let samples = try? await store.hrSamples(deviceId: deviceId, from: row.startTs,
                                                           to: row.endTs, limit: 20_000),
                  let s = ManualWorkoutRescore.scored(windowSamples: samples, profile: up, hrMax: hrMax,
                                                      restingHR: restingHR,
                                                      effortMethod: effortMethod),
                  ManualWorkoutRescore.improves(s, over: row.energyKcal, currentStrain: row.strain,
                                                allowStrainOnlyFill: true)
            else { continue }
            // Never lower a summed kcal: only take the recomputed kcal when it genuinely beats the stored
            // value; a strain-only fill (merged row) keeps the existing summed energyKcal.
            let kcalBeatsStored = (s.kcal ?? 0) > (row.energyKcal ?? 0) + ManualWorkoutRescore.improvementMarginKcal
            let energyKcal = kcalBeatsStored ? s.kcal : row.energyKcal
            updated.append(WorkoutRow(
                startTs: row.startTs, endTs: row.endTs, sport: row.sport, source: row.source,
                durationS: row.durationS, energyKcal: energyKcal, avgHr: s.avgHr, maxHr: s.maxHr,
                strain: s.strain, distanceM: row.distanceM, zonesJSON: row.zonesJSON, notes: row.notes,
                steps: row.steps))
        }
        if !updated.isEmpty {
            _ = try? await store.upsertWorkouts(updated, deviceId: deviceId)
            await MainActor.run { repo.noteWorkoutsChanged() }
        }
    }

    /// Pass 1 has no seeded skin baseline. Attach the deviation before scoring so the score,
    /// explanation, trace and persisted row all consume the same temperature. Internal for regression tests.
    /// `needHours`/`consistency` are the pass's personal Rest inputs (F4) — the SAME pair pass 1 scored the
    /// night's Rest with; the defaults exist only for pure-function tests.
    static func recomputeRecoveryDaily(_ daily: DailyMetric, nightlySkinTempC: Double?,
                                       baselines: AnalyticsEngine.ProfileBaselines,
                                       needHours: Double = AnalyticsEngine.Rest.defaultNeedHours,
                                       consistency: Double? = nil) -> DailyMetric {
        let skinDev = recomputeSkinTempDev(nightlySkinTempC, baselines.skinTemp)
        let input = daily.with(recovery: daily.recovery, skinTempDevC: skinDev, skinTempC: nightlySkinTempC)
        return input.with(recovery: recomputeRecovery(input, baselines, needHours: needHours,
                                                      consistency: consistency),
                          skinTempDevC: skinDev, skinTempC: nightlySkinTempC)
    }

    /// Resolve conservative legacy snapshots before the computed-window upsert can replace them. The date
    /// loop reuses the scorer's own day/window arithmetic instead of parsing calendar dates, keeping both
    /// DST behaviour and today's shortened forward window identical to the scoring read.
    private static func legacyScoreSnapshots(
        store: WhoopStore, computedId: String, from: String, to: String,
        fresh: [DailyMetric], ownerByDay: [String: String],
        nowLocalMidnight: Int, now: Int, scanDays: [LocalDayWindow],
        strictCanonicalAlias: Bool
    ) async -> [String: LegacyScoreSnapshot] {
        let existing = (try? await store.dailyMetrics(deviceId: computedId, from: from, to: to)) ?? []
        let existingByDay = Dictionary(existing.map { ($0.day, $0) }, uniquingKeysWith: { a, _ in a })
        var snapshots: [String: LegacyScoreSnapshot] = [:]
        for day in fresh {
            guard day.avgHrv == nil, let old = existingByDay[day.day], let oldHrv = old.avgHrv,
                  let owner = ownerByDay[day.day] else { continue }
            // F6: the SAME per-day window the scoring loop read this day through (own start, own next
            // start, own offset), so the snapshot's read can never drift from the scoring read.
            guard let window = scanDays.first(where: {
                AnalyticsEngine.dayString(Int($0.start.timeIntervalSince1970), offsetSec: $0.utcOffsetSeconds) == day.day
            }) else { continue }
            let dayStart = Int(window.start.timeIntervalSince1970)
            let readFrom = dayStart - StreamReadCap.lookbackSeconds
            let readTo = sleepReadWindowEnd(dayStart: dayStart, nowLocalMidnight: nowLocalMidnight, now: now,
                                            nextDayStart: Int(window.nextStart.timeIntervalSince1970))
            let alias = strictCanonicalAlias && owner == Repository.whoopSource
            guard (try? await store.legacyWhoop5RRWithheld(
                deviceId: owner, from: readFrom, to: readTo,
                unlabelledAliasOfWhoop5: alias)) == true else { continue }
            snapshots[day.day] = LegacyScoreSnapshot(
                avgHrv: oldHrv, recovery: old.recovery,
                respRateBpm: old.respRateBpm, avgSdnn: old.avgSdnn,
                recoverySource: try? await store.scoreInputSource(
                    deviceId: computedId, day: day.day, key: "recovery"))
        }
        return snapshots
    }

    /// Re-score ONLY the recovery composite for a day against a (re-seeded) baseline. Every other field
    /// in `daily` is baseline-independent and already final from pass 1. Returns nil until the HRV
    /// baseline is usable (RecoveryScorer gates on `hrvBaseline.usable`, i.e. ≥ minNightsSeed valid
    /// nights) , so the honest null-until-4-nights cold-start is free. Mirrors AnalyticsEngine's own
    /// recovery call + Android IntelligenceEngine.recomputeRecovery. (#78)
    private static func recomputeRecovery(_ daily: DailyMetric, _ baselines: AnalyticsEngine.ProfileBaselines,
                                          needHours: Double, consistency: Double?) -> Double? {
        guard let hrvVal = daily.avgHrv, let rhrVal = daily.restingHr, let hrvBase = baselines.hrv else { return nil }
        // Charge enrichment: feed the Rest COMPOSITE (÷100) as the sleep-quality term instead of raw
        // efficiency, and fold in the night's skin-temp deviation. Both come from the persisted daily
        // fields (the raw streams are gone in pass 2). (Charge/Effort/Rest scoring redesign.)
        // F4: scored with the pass's personal need/regularity, so the Charge term IS the night's Rest.
        let restQuality = AnalyticsEngine.Rest.composite(daily: daily, needHours: needHours,
                                                         consistency: consistency).map { $0 / 100.0 } ?? daily.efficiency
        return RecoveryScorer.recovery(hrv: hrvVal, rhr: Double(rhrVal), resp: daily.respRateBpm,
                                       hrvBaseline: hrvBase, rhrBaseline: baselines.restingHR,
                                       respBaseline: baselines.resp, sleepPerf: restQuality,
                                       skinTempDev: daily.skinTempDevC,
                                       hrvLnBaseline: baselines.hrvLn)
    }

    /// The ordered "what shaped it" Charge driver list for one day (SHARED CONTRACT). Pure: it feeds the
    /// SAME inputs `recomputeRecovery` reads (the SAME `restQuality` derivation) into
    /// `RecoveryScorer.chargeDrivers`, whose per-term deltas come from `RecoveryScorer.recovery` verbatim, so
    /// the rows can never diverge from the Charge number written for the day. Empty when a hard input
    /// (HRV / RHR / HRV-baseline) is missing or the baseline isn't usable yet, mirroring `recomputeRecovery`'s
    /// own early-nil so a cold-start night shows the calibrating state rather than fabricated rows.
    private func recomputeChargeDrivers(_ daily: DailyMetric,
                                        _ baselines: AnalyticsEngine.ProfileBaselines,
                                        needHours: Double, consistency: Double?) -> [ChargeDriver] {
        guard let hrvVal = daily.avgHrv, let rhrVal = daily.restingHr, let hrvBase = baselines.hrv else {
            return []
        }
        let restQuality = AnalyticsEngine.Rest.composite(daily: daily, needHours: needHours,
                                                         consistency: consistency).map { $0 / 100.0 } ?? daily.efficiency
        return RecoveryScorer.chargeDrivers(hrv: hrvVal, rhr: Double(rhrVal), resp: daily.respRateBpm,
                                            hrvBaseline: hrvBase, rhrBaseline: baselines.restingHR,
                                            respBaseline: baselines.resp, sleepPerf: restQuality,
                                            skinTempDev: daily.skinTempDevC,
                                            hrvLnBaseline: baselines.hrvLn)
    }

    /// The Charge term-breakdown trace lines for one day (Recovery test mode, Group G). Pure: it feeds the
    /// SAME inputs `recomputeRecovery` does (the SAME `restQuality` derivation) into RecoveryScorer's
    /// side-effect-free `recoveryTrace`, whose returned score IS `RecoveryScorer.recovery` verbatim, so the
    /// trace can never diverge from the Charge number written for the day. Empty when a hard input
    /// (HRV / RHR / HRV-baseline) is missing, mirroring `recomputeRecovery`'s own early-nil. Only CALLED
    /// when `TestCentre.active(.recovery)` is true, so it costs nothing when the mode is off.
    private func recoveryTraceLines(_ daily: DailyMetric, _ baselines: AnalyticsEngine.ProfileBaselines,
                                    needHours: Double, consistency: Double?) -> [String] {
        guard let hrvVal = daily.avgHrv, let rhrVal = daily.restingHr, let hrvBase = baselines.hrv else {
            return ["charge day=\(daily.day) nilScore reason=missingInput "
                + "(hrv/rhr/hrvBaseline required)"]
        }
        let restQuality = AnalyticsEngine.Rest.composite(daily: daily, needHours: needHours,
                                                         consistency: consistency).map { $0 / 100.0 } ?? daily.efficiency
        let (_, trace) = RecoveryScorer.recoveryTrace(
            hrv: hrvVal, rhr: Double(rhrVal), resp: daily.respRateBpm,
            hrvBaseline: hrvBase, rhrBaseline: baselines.restingHR,
            respBaseline: baselines.resp, sleepPerf: restQuality,
            skinTempDev: daily.skinTempDevC,
            hrvLnBaseline: baselines.hrvLn)
        // Prefix each line with the day key so a multi-night export stays parseable, matching the sleep
        // trace's per-day shape. Strip ONLY the leading "charge " token the trace builder writes (every
        // line starts with it), then re-emit as "charge day=<day> ...".
        return trace.map { line in
            let body = line.hasPrefix("charge ") ? String(line.dropFirst("charge ".count)) : line
            return "charge day=\(daily.day) " + body
        }
    }

    /// One day's watch-derived recovery output, keyed by day.
    struct WatchScoredDay: Equatable {
        let day: String
        let recovery: Double?
        let confidence: ScoreConfidence
    }

    /// Compute Apple-Watch recovery (Charge) for the apple-health days that lack a strap recovery.
    ///
    /// The Apple Watch gives DAILY aggregates (an SDNN HRV reading + a resting HR), not a WHOOP-density raw
    /// stream, so the normal `analyzeRecent` raw-HR path (`hr.count >= 200`) never scores these days and the
    /// import leaves `recovery: nil`. This fills that one gap: for each apple-health day it folds the TRAILING
    /// SDNN + RHR history (every earlier apple-health day's `avgHrv` / `restingHr`) into the cross-lane
    /// `WatchRecovery` engine, which mirrors our Charge recovery shape but reads Apple's daily values. It stays
    /// nil + `.calibrating` until there are enough usable nights of HRV baseline, so we never fabricate a number.
    ///
    /// `strapRecoveryDays` are the days a strap (WHOOP / computed) already scored a recovery , those are SKIPPED
    /// so the strap keeps winning (matching the source precedence; we never overwrite a strap recovery with a
    /// lower-density watch one). Pure (no store) so it's unit-tested directly and is the SAME logic
    /// `analyzeRecent` ships. `appleRows` must be chronological (oldest first).
    nonisolated static func watchRecoveries(appleRows: [DailyMetric],
                                strapRecoveryDays: Set<String> = []) -> [WatchScoredDay] {
        let rows = appleRows.sorted { $0.day < $1.day }
        var out: [WatchScoredDay] = []
        for (i, row) in rows.enumerated() where !strapRecoveryDays.contains(row.day) {
            // Trailing baseline history = every earlier apple-health day with a usable value. Today is the
            // current row; the baseline is built from the days BEFORE it so it can't see its own value.
            let prior = rows[..<i]
            let sdnnHistory = prior.compactMap { $0.avgHrv }
            let rhrHistory = prior.compactMap { $0.restingHr.map(Double.init) }
            let res = WatchRecovery.compute(todaySDNN: row.avgHrv,
                                            todayRHR: row.restingHr,
                                            sdnnHistory: sdnnHistory,
                                            rhrHistory: rhrHistory)
            out.append(WatchScoredDay(day: row.day, recovery: res.recovery, confidence: res.confidence))
        }
        return out
    }

    /// Override a day's detected sleep aggregates with the user's hand-corrected window when one of the
    /// night's blocks was edited. Substitutes each edited block (matched by its stable startTs, else — S5 —
    /// by overlap, `matchEditsToDetected`) for its detected twin and recomputes totalSleep / efficiency / stage minutes from the reshaped stages, so
    /// the Rest composite and recovery score the corrected sleep , not the auto-detected window. No edit
    /// touching the night → the detected daily is returned unchanged. (#318)
    /// #299: the edited / hand-logged sleep rows that belong to `day` — the ones whose edits may be folded
    /// into THAT day's sleep total. An edit belongs to the day its night ENDS on (`dayString(endTs)`),
    /// matching AnalyticsEngine's end-day session bucket; `endTs` is stable under a bedtime edit (only the
    /// onset moves). Scoping this per day is the fix: the edit set was built window-wide and
    /// `sleepEditedDaily` folds any row that isn't a twin of a day's detected sessions in as a "manual"
    /// block, so one edit / nap leaked its total onto EVERY night. Byte-identical twin of Android
    /// `IntelligenceEngine.editedRowsForDay`.
    static func editedRowsForDay(_ editedRows: [CachedSleepSession], day: String,
                                 tzOffsetSeconds: Int) -> [CachedSleepSession] {
        editedRows.filter { AnalyticsEngine.dayString($0.endTs, offsetSec: tzOffsetSeconds) == day }
    }

    /// Fraction of the SHORTER of (edited row, detected block) their spans must share for an edit whose own
    /// startTs no longer matches any detected block to be matched to that block instead (S5).
    nonisolated static let editOverlapMatchFrac = 0.5

    /// S5: re-key the day's edits onto the detected blocks they now describe. Edits are stored under the
    /// detected startTs they were made on, but a re-score (the onset trim, a recipe change) can move that
    /// startTs — and an exact-startTs match then failed: the edited night became an unmatched "manual" block
    /// sitting next to a fresh detected block of the same night, and the day counted the night twice.
    ///
    /// An edit whose key still matches a detected block keeps it. Any other edit is matched to the unclaimed
    /// detected block it overlaps most, when that overlap (effective spans, edited onsets honoured) is at least
    /// `editOverlapMatchFrac` of the shorter span; it is then keyed by THAT block's startTs, so the ordinary
    /// substitution replaces the block with the edit. An edit that overlaps nothing stays a twinless manual
    /// block (a hand-logged nap), as before. `covered` names the OTHER detected blocks lying mostly (≥ half)
    /// inside a re-keyed edit — the rest of a night the new recipe split — which the edit already accounts
    /// for. Pure.
    nonisolated static func matchEditsToDetected(_ editsByStart: [Int: CachedSleepSession],
                                                 detected: [CachedSleepSession])
        -> (edits: [Int: CachedSleepSession], covered: Set<Int>) {
        func span(_ s: CachedSleepSession) -> Int { max(0, s.endTs - s.effectiveStartTs) }
        func overlap(_ a: CachedSleepSession, _ b: CachedSleepSession) -> Int {
            max(0, min(a.endTs, b.endTs) - max(a.effectiveStartTs, b.effectiveStartTs))
        }
        let detectedStarts = Set(detected.map { $0.startTs })
        var out: [Int: CachedSleepSession] = [:]
        var claimed = Set<Int>()
        for (start, e) in editsByStart where detectedStarts.contains(start) {
            out[start] = e
            claimed.insert(start)
        }
        var rekeyed: [CachedSleepSession] = []
        for (start, e) in editsByStart.sorted(by: { $0.key < $1.key }) where !detectedStarts.contains(start) {
            var best: (start: Int, overlap: Int)? = nil
            for d in detected where !claimed.contains(d.startTs) {
                let ov = overlap(e, d)
                let shorter = min(span(e), span(d))
                guard ov > 0, shorter > 0, Double(ov) >= editOverlapMatchFrac * Double(shorter) else { continue }
                if best == nil || ov > best!.overlap { best = (start: d.startTs, overlap: ov) }
            }
            if let best {
                out[best.start] = e
                claimed.insert(best.start)
                rekeyed.append(e)
            } else if out[start] == nil {
                out[start] = e
            }
        }
        var covered = Set<Int>()
        for d in detected where !claimed.contains(d.startTs) {
            let dSpan = span(d)
            if dSpan > 0, rekeyed.contains(where: { Double(overlap($0, d)) >= 0.5 * Double(dSpan) }) {
                covered.insert(d.startTs)
            }
        }
        return (edits: out, covered: covered)
    }

    private func sleepEditedDaily(_ daily: DailyMetric, detected detectedIn: [CachedSleepSession],
                                 editsByStart editsIn: [Int: CachedSleepSession],
                                 habitualMidsleepSec: Int?) -> DailyMetric {
        guard !editsIn.isEmpty else { return daily }
        // S5: match edits to the detected blocks by OVERLAP, not only by the exact startTs they were saved on.
        let matched = Self.matchEditsToDetected(editsIn, detected: detectedIn)
        let editsByStart = matched.edits
        let detected = detectedIn.filter { !matched.covered.contains($0.startTs) }
        let detectedTuples = detected.map { (startTs: $0.startTs, stagesJSON: $0.stagesJSON) }
        let editedStages = editsByStart.mapValues { $0.stagesJSON }
        // A hand-logged nap is a userEdited row with NO detected twin , it would never be
        // visited by the substitution pass, so its minutes were dropped from the day's Rest
        // total. Pass those twinless rows through the union channel so they fold in. (#518/#508)
        let detectedStarts = Set(detected.map { $0.startTs })
        let manualTuples = editsByStart
            .filter { !detectedStarts.contains($0.key) }
            .map { (startTs: $0.key, stagesJSON: $0.value.stagesJSON) }
        // #525/#547: supply each block's EFFECTIVE onset (audit finding C / #8) keyed by its stable
        // detected startTs, plus the device tz offset + learned habitual midsleep, so the edited recompute
        // picks the SAME MAIN NIGHT the Sleep tab shows. The onset must be the user-CORRECTED bedtime
        // (`startTsAdjusted ?? startTs`) when a block was edited, NOT the immutable detected start , a
        // bedtime edit crossing the overnight boundary would otherwise let the seam and the Sleep tab pick
        // different blocks. For a detected block the effective onset is its edited twin's effectiveStartTs
        // (an edit moves the onset) when edited, else the detected block's own effectiveStartTs; for a
        // twinless manual block it's that row's effectiveStartTs. Without these the seam falls back to the
        // legacy SUM and an overnight+nap day would re-include the nap in the headline total.
        var onsetByStart: [Int: Int] = [:]
        for d in detected {
            onsetByStart[d.startTs] = editsByStart[d.startTs]?.effectiveStartTs ?? d.effectiveStartTs
        }
        for (start, edit) in editsByStart where !detectedStarts.contains(start) {
            onsetByStart[start] = edit.effectiveStartTs
        }
        guard let r = SleepStageTotals.dailyAggregateHonoringEdits(detected: detectedTuples,
                                                                   edited: editedStages,
                                                                   manual: manualTuples,
                                                                   onsetByStart: onsetByStart,
                                                                   offsetSec: TimeZone.current.secondsFromGMT(),
                                                                   habitualMidsleepSec: habitualMidsleepSec),
              r.editApplied else { return daily }
        let agg = r.sleep
        // Stages measured for a part of the night only are not the night's stages: absent, so the scores leave
        // that term out instead of reading it as a night without deep sleep.
        let known = agg.stagesKnown
        return daily.with(totalSleepMin: agg.totalSleepMin, efficiency: agg.efficiency,
                          deepMin: known ? agg.deepMin : nil, remMin: known ? agg.remMin : nil,
                          lightMin: known ? agg.lightMin : nil)
    }

    /// Corrected start → the start its row is stored under, for the rows where the two differ.
    nonisolated static func editedRowStarts(_ rows: [CachedSleepSession]) -> [Int: Int] {
        Dictionary(rows.filter { $0.effectiveStartTs != $0.startTs }.map { ($0.effectiveStartTs, $0.startTs) },
                   uniquingKeysWith: { a, _ in a })
    }

    nonisolated static func underRowStart(_ s: CachedSleepSession, _ rowStart: [Int: Int]) -> CachedSleepSession {
        guard let row = rowStart[s.startTs] else { return s }
        return CachedSleepSession(startTs: row, endTs: s.endTs, efficiency: s.efficiency, restingHr: s.restingHr,
                                  avgHrv: s.avgHrv, stagesJSON: s.stagesJSON, startTsAdjusted: s.startTs,
                                  stagingSparse: s.stagingSparse)
    }

    nonisolated static func underRowStart<V>(_ byStart: [Int: V], _ rowStart: [Int: Int]) -> [Int: V] {
        guard !rowStart.isEmpty else { return byStart }
        return Dictionary(byStart.map { (rowStart[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    /// Re-derive the skin-temperature deviation (°C) for a night against the freshly-seeded personal
    /// baseline, mirroring the avgHrv→recovery re-score. Nil when the night had no wear-gated mean or
    /// the skin-temp baseline isn't usable yet (< minNightsSeed) , honest cold-start. Rounded to 2 dp
    /// to match the imported/demo precision. APPROXIMATE.
    private static func recomputeSkinTempDev(_ nightly: Double?, _ base: BaselineState?) -> Double? {
        guard let v = nightly, let b = base, b.usable else { return nil }
        return (Baselines.deviation(v, state: b).delta * 100.0).rounded() / 100.0
    }

    /// The user's habitual midsleep (local time-of-day seconds), or nil under `habitualMinDays` of
    /// history (cold-start). Reads the stored sleep sessions (imported + computed) over the window, makes
    /// one `HistoryBlock` per session , start/end are the EFFECTIVE (edited) bounds so a corrected bedtime
    /// is learned, dayKey is the LOCAL calendar day of the midpoint , and defers to
    /// `SleepStageTotals.habitualMidsleepSec`, which keeps the longest block per day (naps drop out). The
    /// imported + computed sets can overlap; both are unioned and the learner de-dupes per day by length.
    /// (#547) Mirrors the Android `computeHabitualSleep`.
    /// CONSUME (#531 / H8): the prior pass's persisted v18 BAND sleep_state for sessions overlapping
    /// `[from, to]`, expanded to timestamped `(ts, state)` samples on the 30 s epoch grid, for the H7
    /// morning-stillness guard's re-onset confirmation. Reads the computed sessions in the window, then each
    /// one's persisted per-epoch sleep_state (NULL when never banded , first pass / imported night), and maps
    /// epoch `i` to `startTs + i*30`. Empty when nothing is banded yet, so the guard simply falls back to the
    /// HR bar. Honest: only real banded states are surfaced, never a fabricated reading. The grid here mirrors
    /// `SleepStager`'s 30 s epoch grid, so an epoch's timestamp lands inside the candidate run it scores.
    /// `nonisolated static` (FIX 1): touches only the `store` actor + value params, so the off-main scan
    /// loop calls it without hopping back to the main actor each iteration. Logic identical.
    nonisolated static func bandSleepStateSamples(computedId: String, from: Int, to: Int,
                                                  store: WhoopStore) async -> [(ts: Int, state: Int)] {
        let epochS = 30
        // #899: collapse overlapping timebase-shifted duplicates BEFORE consuming band state. A stale
        // re-banked copy of the night would otherwise feed "asleep" epochs at the OLD times into the H7
        // re-onset guard, letting the stale block keep confirming itself. Read-side only (no bank-recency
        // witness here); the store itself is healed post-upsert in analyzeRecent.
        // Timing-only read: the dedup reads only bounds + `userEdited`, and the expansion below only `startTs`.
        let sessions = SleepSessionDedup.dedupe(
            (try? await store.sleepSessionTimings(deviceId: computedId, from: from, to: to,
                                                  limit: 4000)) ?? []).kept
        // One range read of the window's banked band state, keyed by startTs, instead of a single-row SELECT
        // per kept session. We still expand ONLY the kept (deduped) sessions, in order, so the output is
        // identical to the old per-session loop — just without the N round-trips.
        let stateByStart = (try? await store.sessionSleepStates(deviceId: computedId,
                                                                from: from, to: to)) ?? [:]
        var samples: [(ts: Int, state: Int)] = []
        for s in sessions {
            guard let states = stateByStart[s.startTs], !states.isEmpty else { continue }
            for (i, st) in states.enumerated() {
                samples.append((ts: s.startTs + i * epochS, state: st))
            }
        }
        return samples
    }

    /// One banked night for the personal sleep-HR baseline (S4): its bounds and stored resting HR.
    struct SleepHRNight: Sendable, Equatable {
        let start: Int
        let end: Int
        let restingHR: Int?
    }

    /// How far back (seconds) a night may lie and still feed a later night's personal sleep-HR baseline — the
    /// same 30-day horizon the pass-global value used, so a wearer returning after months starts cold rather
    /// than on a stale era.
    nonisolated static let sleepHRBaselineHorizonS = 30 * 86_400

    /// The banked nights the personal sleep-HR baseline is taken from: the imported + computed sessions in the
    /// window, overlap-deduplicated the same way `computeHabitualSleep` does it, sorted by END.
    private static func bankedSleepHRNights(
        store: WhoopStore, importedId: String, computedId: String, windowStart: Int, windowEnd: Int, limit: Int
    ) async -> [SleepHRNight] {
        // Timing-only reads: the dedup reads bounds + `userEdited`, the nights bounds + `restingHr`.
        let imported = (try? await store.sleepSessionTimings(deviceId: importedId, from: windowStart,
                                                             to: windowEnd, limit: limit)) ?? []
        let computed = (try? await store.sleepSessionTimings(deviceId: computedId, from: windowStart,
                                                             to: windowEnd, limit: limit)) ?? []
        return SleepSessionDedup.dedupe(imported + computed).kept
            .map { SleepHRNight(start: $0.effectiveStartTs, end: $0.endTs, restingHR: $0.restingHr) }
            .sorted { $0.end < $1.end }
    }

    /// The personal overnight HR baseline for the night scored on the day starting at `before` (S4): the
    /// `SleepStager.trailingSleepHRBaseline` of the banked nights (`nights`, sorted by end) that ENDED before
    /// it and within `sleepHRBaselineHorizonS`, ROUNDED TO 1 BPM (the band is ×1.15 of it, so a finer value
    /// only churns caches). nil under the helper's minimum (cold start). As-of, so re-scoring an old night
    /// uses the level of ITS era, never today's. Pure.
    nonisolated static func asOfSleepHRBaseline(_ nights: [SleepHRNight], before: Int) -> Double? {
        // First index whose night ends at/after `before` (binary search; `nights` is sorted by end).
        var lo = 0, hi = nights.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if nights[mid].end < before { lo = mid + 1 } else { hi = mid }
        }
        let horizon = before - sleepHRBaselineHorizonS
        let prior = nights[..<lo].filter { $0.end >= horizon }
        guard let v = SleepStager.trailingSleepHRBaseline(
            nights: prior.map { (start: $0.start, end: $0.end, restingHR: $0.restingHR) }) else { return nil }
        return v.rounded()
    }

    /// Habitual midsleep (local seconds) AND the trailing per-night sleep DURATIONS (hours,
    /// chronological) from the stored sessions over the window — the longest block per LOCAL day, so
    /// naps drop out. One read serves both the main-night midsleep learner (#547) and the personal
    /// sleep-need + regularity that thread into `analyzeDay` (Wave 0 · SL1/T1). The midsleep result is
    /// byte-identical to before; the nightly-hours output is the Swift-side extension.
    private static func computeHabitualSleep(
        store: WhoopStore, importedId: String, computedId: String,
        windowStart: Int, windowEnd: Int, offsetSec: Int
    ) async -> (midsleepSec: Int?, nightlyHours: [Double]) {
        // Timing-only reads: the dedup reads bounds + `userEdited`, the learner bounds + `efficiency`.
        let imported = (try? await store.sleepSessionTimings(deviceId: importedId, from: windowStart,
                                                             to: windowEnd, limit: 4000)) ?? []
        let computed = (try? await store.sleepSessionTimings(deviceId: computedId, from: windowStart,
                                                             to: windowEnd, limit: 4000)) ?? []
        // #899: collapse overlapping timebase-shifted duplicates BEFORE the learner sees the history.
        // A stale re-banked copy of a night lands on a DIFFERENT day key, so the per-day longest-block
        // de-dup below never caught it and the learned midsleep drifted toward the stale timing, which
        // then steered the main-night pick (day assignment) to the stale block. The same collapse also
        // covers an imported night and its computed twin (the longest capture wins, exactly what the
        // per-day length rule chose anyway).
        let merged = SleepSessionDedup.dedupe(imported + computed).kept
        // Longest block per LOCAL day (naps drop out), chosen by in-bed SPAN — reused for BOTH the
        // midsleep learner and the per-night durations (Wave 0 · SL1/T1), so the two can never read a
        // different history. For the DURATIONS we keep TST (span × efficiency), NOT the in-bed span:
        // the need/regularity estimate must be in the same asleep-time units as the `tstSeconds` Rest
        // scores against, or need reads systematically high (validated on real data — an in-bed span
        // over-counts ~0.85 h vs TST). Efficiency is 0..1 (post the v26 unit-heal); a rare nil main
        // night falls back to a typical 0.9.
        var longestByDay: [String: (span: Int, tstHours: Double)] = [:]
        let blocks = merged.compactMap { s -> SleepStageTotals.HistoryBlock? in
            let start = s.effectiveStartTs, end = s.endTs
            guard end > start else { return nil }
            let mid = start + (end - start) / 2
            let dayKey = AnalyticsEngine.dayString(mid, offsetSec: offsetSec)
            let span = end - start
            if span > (longestByDay[dayKey]?.span ?? 0) {
                let eff = s.efficiency.flatMap { (0.0 < $0 && $0 <= 1.0) ? $0 : nil } ?? 0.9
                longestByDay[dayKey] = (span, Double(span) / 3600.0 * eff)
            }
            return SleepStageTotals.HistoryBlock(start: start, end: end, dayKey: dayKey)
        }
        let midsleep = SleepStageTotals.habitualMidsleepSec(blocks, offsetSec: offsetSec)
        // Chronological (day-key string sort == date order) so a recent-window suffix is well-defined.
        let nightlyHours = longestByDay.keys.sorted().compactMap { longestByDay[$0]?.tstHours }
        return (midsleep, nightlyHours)
    }

    /// Floor a unix-seconds timestamp to 00:00:00 of its UTC calendar day. Mirrors the Android
    /// IntelligenceEngine.midnightUtc; the floorMod form is correct for any sign.
    nonisolated static func midnightUtc(_ ts: Int) -> Int { ts - floorMod(ts, 86_400) }

    /// Floor a unix-seconds timestamp to 00:00:00 of its LOCAL calendar day (#277). `offsetSec` is
    /// seconds EAST of UTC. Shift into local time, floor to the local day, shift back:
    /// `ts - floorMod(ts + offsetSec, 86400)`. floorMod keeps the floor correct for negative offsets
    /// and negative timestamps. `offsetSec == 0` reduces exactly to `midnightUtc`. Mirrors the
    /// Android IntelligenceEngine.midnightLocal byte-for-byte.
    nonisolated static func midnightLocal(_ ts: Int, offsetSec: Int) -> Int {
        ts - floorMod(ts + offsetSec, 86_400)
    }

    /// Euclidean modulo (result has the sign of the divisor) , matches Kotlin/Java Math.floorMod, so
    /// the LOCAL-midnight floor is identical across platforms for any sign of ts/offset. Swift's `%`
    /// is a remainder (sign of the dividend), which would mis-floor negative inputs.
    nonisolated private static func floorMod(_ a: Int, _ b: Int) -> Int {
        let r = a % b
        return (r != 0 && (r < 0) != (b < 0)) ? r + b : r
    }
}

// `internal`, not `private`: the two `with(...)` rebuilds below are the seams a new DailyMetric column
// is most easily dropped at (they respell every field by name), so StrandTests asserts them directly
// rather than through a copy that could drift. Nothing outside this module can see them either way.
extension DailyMetric {
    /// Rebuild with the exact legacy R-R-derived snapshot while keeping every other freshly-scored cell.
    func with(avgHrv hrv: Double, recovery r: Double?, respRateBpm resp: Double?,
              avgSdnn sdnn: Double?) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: totalSleepMin, efficiency: efficiency, deepMin: deepMin,
                    remMin: remMin, lightMin: lightMin, disturbances: disturbances, restingHr: restingHr,
                    avgHrv: hrv, recovery: r, strain: strain, exerciseCount: exerciseCount,
                    spo2Pct: spo2Pct, skinTempDevC: skinTempDevC, respRateBpm: resp,
                    steps: steps, activeKcalEst: activeKcalEst,
                    spo2Red: spo2Red, spo2Ir: spo2Ir, avgSdnn: sdnn, skinTempC: skinTempC,
                    sleepHrOnly: sleepHrOnly)
    }

    /// Rebuild the immutable DailyMetric with a substituted recovery + skin-temp deviation
    /// (the struct has no `copy()`). (#78)
    func with(recovery r: Double?, skinTempDevC sd: Double?, skinTempC sa: Double?) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: totalSleepMin, efficiency: efficiency, deepMin: deepMin,
                    remMin: remMin, lightMin: lightMin, disturbances: disturbances, restingHr: restingHr,
                    avgHrv: avgHrv, recovery: r, strain: strain, exerciseCount: exerciseCount,
                    spo2Pct: spo2Pct, skinTempDevC: sd, respRateBpm: respRateBpm,
                    steps: steps, activeKcalEst: activeKcalEst,
                    spo2Red: spo2Red, spo2Ir: spo2Ir, avgSdnn: avgSdnn, skinTempC: sa,
                    sleepHrOnly: sleepHrOnly)
    }

    /// Rebuild with substituted sleep-derived fields (a user-corrected wake window), leaving every
    /// non-sleep field untouched. Used by `sleepEditedDaily` so Rest/recovery score the edited sleep. (#318)
    func with(totalSleepMin tsm: Double?, efficiency eff: Double?,
              deepMin dm: Double?, remMin rm: Double?, lightMin lm: Double?) -> DailyMetric {
        DailyMetric(day: day, totalSleepMin: tsm, efficiency: eff, deepMin: dm, remMin: rm, lightMin: lm,
                    disturbances: disturbances, restingHr: restingHr, avgHrv: avgHrv, recovery: recovery,
                    strain: strain, exerciseCount: exerciseCount, spo2Pct: spo2Pct,
                    skinTempDevC: skinTempDevC, respRateBpm: respRateBpm, steps: steps,
                    activeKcalEst: activeKcalEst, spo2Red: spo2Red, spo2Ir: spo2Ir, avgSdnn: avgSdnn,
                    skinTempC: skinTempC, sleepHrOnly: sleepHrOnly)
    }
}

extension IntelligenceEngine {
    /// Merge one metric's on-device pass-1 nightly values into the imported-history map.
    /// Imported (cloud) values WIN per day; the computed estimate only fills days the import
    /// does not cover at all (key absent). Twin of the Kotlin `mergeNightlyIntoHistory`.
    nonisolated static func mergeNightlyIntoHistory(
        _ hist: inout [String: Double?], _ nightly: [String: Double?]
    ) {
        // `hist` values are themselves Optional, so `hist[day] == nil` is only
        // true when the KEY is absent — an imported row with a nil value is
        // `.some(.none)` and would shadow the real computed night forever,
        // starving the baseline (the "Needs the strap" bug). Imported non-nil
        // wins; a nil (or absent) slot is backfilled by the computed value.
        for (day, v) in nightly {
            if let existing = hist[day], existing != nil { continue }  // imported non-nil wins
            hist[day] = v
        }
    }
}

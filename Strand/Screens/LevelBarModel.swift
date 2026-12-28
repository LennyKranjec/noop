import Foundation
import StrandAnalytics
import StrandImport
import SwiftUI
import WhoopStore

// LevelBarModel.swift — what the level strip reads.
//
// The one place the shell asks for a level. It reads the repository's already-loaded days, the four
// series the formula needs, and the frozen baselines, and produces the snapshot the bar renders.
//
// ONE LEVEL A DAY, AND EVERY DAY FROM THE LEDGER. A day's level is written to `LevelLedger` once its night
// has landed (or at its deadline) and read back unchanged every time after that — see `LevelDayFreeze`
// and `LevelLedger`. The refresh counter still drives this, because a day has to be written the first
// time its night arrives, but nothing shown here is ever computed on the spot: the headline, the arrows,
// the means and the timeline all read the ledger, and a day missing from it is a gap.
//
// ONE MODEL FOR THE WHOLE APP. The shell's strip and the Health tab used to own an instance each, and
// both raced to freeze the same morning from their own snapshot of the store. There is one now,
// `LevelBarModel.shared`, and one load at a time: a load that a newer one has overtaken stops where it is.
//
// IT NEVER THROWS AND NEVER BLOCKS THE BAR. Every read is best-effort: a store that is not ready yet
// produces no snapshot, and the strip draws its empty state rather than a zero.

/// One input the level was computed WITHOUT, and what would bring it in.
///
/// The engine hands a missing metric's weight to the ones that have data, which is honest arithmetic but
/// invisible: a level missing VO₂max and strength reads exactly like one that has them. The sheet names
/// what is absent so the wearer can tell a level that is low from one that is merely partial.
enum LevelMissingInput: String, CaseIterable, Identifiable {
    case restorativeSleep, sleepDuration, hrv, regularity, rhr, vo2max, respRate, strength, trainingLoad, cardio, daytimeCalm, steps

    var id: String { rawValue }

    var label: String {
        switch self {
        case .restorativeSleep: return "Deep + REM sleep"
        case .sleepDuration: return "Sleep length"
        case .hrv: return "Night HRV"
        case .regularity: return "Sleep regularity"
        case .rhr: return "Resting heart rate"
        case .vo2max: return "VO₂max"
        case .respRate: return "Respiratory rate"
        case .strength: return "Strength"
        case .trainingLoad: return "Training load"
        case .cardio: return "Cardio"
        case .daytimeCalm: return "Daytime calm"
        case .steps: return "Steps"
        }
    }

    var hint: String {
        switch self {
        case .restorativeSleep: return "No staged night in the last 7 days."
        case .sleepDuration: return "Needs 3 of the last 7 nights with a sleep length."
        case .hrv: return "No night HRV in the last 7 days."
        case .regularity: return "Needs two nights in a row with bed and wake times."
        case .rhr: return "No resting heart rate in the last 7 days."
        case .vo2max: return "No estimate yet: record runs or brisk walks with GPS, or add your waist in the profile."
        case .respRate: return "No respiratory rate in the last 7 days."
        case .strength: return "No lifting in the last 12 weeks: import your lifting log."
        case .trainingLoad: return "No lifting volume logged in the last 6 months."
        case .cardio: return "No cardio session in the last 6 months."
        case .daytimeCalm: return "Wear the strap during the day so calm hours can be scored."
        case .steps: return "No step count, so the step multiplier is not applied."
        }
    }

    /// What `inputs` is missing. Meditation is never listed: a day without one is a zero, not a gap.
    static func from(_ inputs: LevelInputs) -> [LevelMissingInput] {
        var out: [LevelMissingInput] = []
        if inputs.restorativeMin == nil { out.append(.restorativeSleep) }
        if inputs.sleepDurationRatio == nil { out.append(.sleepDuration) }
        if inputs.hrv == nil && inputs.sleepHrv == nil { out.append(.hrv) }
        if inputs.regularityMin == nil { out.append(.regularity) }
        if inputs.rhr == nil { out.append(.rhr) }
        if inputs.vo2max == nil { out.append(.vo2max) }
        if inputs.respRate == nil { out.append(.respRate) }
        if inputs.strengthIndex == nil { out.append(.strength) }
        if inputs.chronicLoad == nil { out.append(.trainingLoad) }
        if inputs.cardioLoad == nil { out.append(.cardio) }
        if inputs.daytimeRmssd == nil { out.append(.daytimeCalm) }
        if inputs.steps == nil { out.append(.steps) }
        return out
    }
}


@MainActor
final class LevelBarModel: ObservableObject {

    /// The one instance: the shell's strip, the Health tab and the morning brief all read this.
    static let shared = LevelBarModel()

    @Published private(set) var trend: LevelTrendSnapshot?
    /// Every scored day over the span the timeline asked for, oldest first.
    @Published private(set) var history: [LevelPoint] = []
    @Published private(set) var loadingHistory = false
    /// The best each part reached over the span the timeline last loaded. Empty until it has.
    @Published private(set) var partBests: [LevelPart: Double] = [:]
    /// The best each part ever reached, over every ledger entry. Independent of the sheet's span.
    @Published private(set) var partBestsAll: [LevelPart: Double] = [:]
    /// The best each part reached over the last 30 days (ending on the shown day).
    @Published private(set) var partBests30: [LevelPart: Double] = [:]
    /// The inputs the shown day's level was computed without.
    @Published private(set) var missing: [LevelMissingInput] = [] {
        didSet { Self.lastMissing = missing }
    }
    /// The day whose level is shown: today's once it is written, and until then the ONE stand-in day held
    /// for it (`LevelDayFreeze.standIn`) — so this moves at most once per level day.
    @Published private(set) var shownDay: String?
    /// The newest day with any lifting data the level can read (strength index or muscle volume), or nil
    /// when there is none — so "Strength missing" can say WHY: the strength term looks back 12 weeks and
    /// training load 6 months, and a log last imported before that is honestly out of the window.
    @Published private(set) var lastLiftingDataDay: String?
    /// The latest `missing`, for the coach's context.
    static var lastMissing: [LevelMissingInput] = []

    /// Whether an import, a strap offload or an analysis pass is writing to the store right now. Nothing
    /// is settled while it is — a day scored mid-import is scored from half its rows. Installed by
    /// `AppModel` at launch; until then nothing counts as in flight.
    var dataInFlight: @MainActor () -> Bool = { false }

    /// The flag the one-off "start from an empty ledger" used to be keyed on, before the ledger carried
    /// its own epoch. Removed on the epoch reset; nothing reads it.
    private static let retiredResetKey = "level.ledger.postRescoreReset.v1"

    /// How long to wait before looking again when the store was being written.
    private static let retrySeconds: UInt64 = 20

    private let ledger: LevelLedger

    /// The refresh counter the last COMPLETED load read the store at.
    private var lastLoadedTick: Int = -1
    /// Bumped by every load. A load that finds it moved on after an await has been overtaken and stops;
    /// the load that overtook it publishes.
    private var generation = 0
    /// The span the timeline last asked for, so a load that writes new days can redraw it.
    private var historySpan: Int?

    /// THE LOAD RUNS IN A TASK THIS MODEL OWNS, not in the caller's. The callers are views' `.task`s, and
    /// SwiftUI cancels those whenever the view goes: the load used to stop on that cancellation without
    /// publishing, so tapping START THE DAY — which closes the brief whose task was loading — left the
    /// strip on yesterday, unmarked. A load now runs to the end whoever was waiting for it.
    private var loadTask: Task<Void, Never>?
    private var loadTaskTick: Int?
    /// A reload booked for later: when the store stops being written, or when the level day next becomes
    /// writable (see `bookSettleCheck`). Only one at a time; an earlier booking replaces a later one.
    private var retryTask: Task<Void, Never>?
    /// When `retryTask` fires.
    private var retryAt: Date?

    /// When the level day's night counts as over (its wake + `LevelLedger.wakeSettle`), while that day is
    /// still unwritten — so the morning brief can keep looking until then. Nil when unknown or written.
    private(set) var levelDayWakeSettledAt: Date?

    /// The series behind the last load, what they were read at, and over how many days.
    ///
    /// PERF: reading them is a dozen full-history series reads plus the workout log, and they are the
    /// same reads for the same data, so they are kept until the data behind them changes. The key carries
    /// the calendar day too: daytime calm and meditation are banked without moving any refresh counter,
    /// and the day they matter for is always the one before a day that has just begun.
    private var cachedSeries: (key: String, width: Int, series: LevelSeries)?

    /// What today's level is still waiting for, in words (see `LevelLedger.pendingReason`).
    private var pendingReason: String?

    /// What would move the level most, from the values as they stand (see `refreshLevers`).
    private(set) var levers: [MetricLever] = []
    /// The readings `levers` were worked out from.
    private var leversKey: String?
    /// The day's last levers, so a launch opens on them instead of on the morning's.
    private static let leversStoreKey = "level.liveLevers.v1"
    private struct StoredLevers: Codable {
        let day: String
        let levers: [MetricLever]
    }

    init(ledger: LevelLedger = .shared) {
        self.ledger = ledger
        if let data = UserDefaults.standard.data(forKey: Self.leversStoreKey),
           let stored = try? JSONDecoder().decode(StoredLevers.self, from: data),
           stored.day == LevelWiring.key(from: Date()) {
            levers = stored.levers
        }
    }

    /// Work out the levers again when a reading behind them has changed.
    ///
    /// THE LEVEL IS HELD FOR THE DAY, THE LEVERS ARE NOT (owner, 2026-12). They used to be read off the
    /// frozen level, so a night that landed later changed nothing until the next morning. The inputs are the
    /// level's own 7-day means and loads, taken for today.
    ///
    /// PERF: keyed on the readings themselves, not on the refresh counter: a refresh that brought only steps
    /// or heart rate reads nothing here.
    private func refreshLevers(repo: Repository, calendar: Calendar, generation gen: Int) async {
        let today = LevelWiring.key(from: Date(), calendar: calendar)
        let from = LevelWiring.shift(today, -LevelEngine.rollingDays, calendar) ?? today
        func fingerprint() -> String {
            var key = "\(today)|\(repo.workoutsSeq)"
            for d in repo.days where d.day >= from && d.day <= today {
                key += "|\(d.day),\(d.avgHrv ?? -1),\(d.restingHr ?? -1),\(d.respRateBpm ?? -1)"
                key += ",\(d.totalSleepMin ?? -1),\(d.deepMin ?? -1),\(d.remMin ?? -1)"
            }
            return key
        }
        guard fingerprint() != leversKey else { return }
        let series = await readSeries(repo: repo, backfill: false)
        guard gen == generation, !dataInFlight() else { return }
        let key = fingerprint()
        let days = repo.days
        let baselines = LevelBaselineStore.resolve {
            LevelWiring.baselineHistory(days: days, series: series, calendar: calendar)
        }
        let inputs = LevelLedger.sanitized(LevelWiring.dayInputs(byDay: LevelWiring.byDay(days), day: today,
                                                                 series: series, calendar: calendar))
        let next = LevelDrivers.metricLevers(inputs: inputs, baselines: baselines)
        leversKey = key
        guard next != levers else { return }
        levers = next
        if let data = try? JSONEncoder().encode(StoredLevers(day: today, levers: next)) {
            UserDefaults.standard.set(data, forKey: Self.leversStoreKey)
        }
    }

    /// Load today's level and the two comparison points, unless nothing has changed since last time.
    func refresh(repo: Repository, tick: Int) async {
        guard tick != lastLoadedTick else { return }
        // A second caller for the same data waits for the load already running rather than starting one.
        if let running = loadTask, loadTaskTick == tick {
            await running.value
            return
        }
        await startLoad(repo: repo, tick: tick)
    }

    /// Force a reload — used when a screen knows the underlying data changed, or the day turned.
    func reload(repo: Repository) async {
        await startLoad(repo: repo, tick: nil)
    }

    private func startLoad(repo: Repository, tick: Int?) async {
        let seq = repo.refreshSeq
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // THE TICK IS RECORDED ONLY ONCE THE LOAD HAS FINISHED. Recorded up front, a load that was then
            // overtaken left the tick marked as loaded, and the next caller for it did nothing.
            if await self.load(repo: repo) { self.lastLoadedTick = seq }
        }
        loadTask = task
        loadTaskTick = tick
        await task.value
        if loadTask == task {
            loadTask = nil
            loadTaskTick = nil
        }
    }

    /// One load. True when it ran to the end; false when a newer one overtook it.
    private func load(repo: Repository) async -> Bool {
        generation += 1
        let gen = generation
        let calendar = Calendar.current
        ledger.retryLoadIfNeeded()
        // AN EMPTY STORE DOES NOT BLANK A WRITTEN LEVEL. There is nothing to settle a new day from, but
        // the ledger still holds every day that was written; clearing the snapshot here dropped the
        // headline to "–" and brought it back on the next load, which is one more move of a number that
        // must not move.
        guard !repo.days.isEmpty else {
            publish(calendar: calendar)
            return true
        }
        // NOTHING IS WRITTEN UNTIL THE NIGHTS HAVE BEEN RE-SCORED. The one-shot full-history pass
        // (`IntelligenceEngine.runNightlyMetricsRescoreIfNeeded`) re-derives every night's resting HR,
        // HRV, breathing and sleep window with the current methods; a day frozen before it finished would
        // be frozen on the old figures for good. Until the flag is set the strip shows what is there and
        // writes nothing — and the launch sequence reloads this the moment the flag is set.
        let rescoreDone = UserDefaults.standard.bool(forKey: IntelligenceEngine.nightlyMetricsRescoreFlagKey)
        if LevelLedger.maySettle(rescoreDone: rescoreDone, dataInFlight: dataInFlight()) {
            await settlePending(repo: repo, calendar: calendar, generation: gen)
            guard gen == generation else { return false }
        } else if rescoreDone {
            // The store is being written: look again shortly, once it has settled.
            scheduleRetry(repo: repo)
        }
        notePendingReason(repo: repo, calendar: calendar)
        publish(calendar: calendar)
        if LevelLedger.maySettle(rescoreDone: rescoreDone, dataInFlight: dataInFlight()) {
            await refreshLevers(repo: repo, calendar: calendar, generation: gen)
            guard gen == generation else { return false }
            publish(calendar: calendar)
        }
        if let span = historySpan { rebuildHistory(spanDays: span, calendar: calendar) }
        if rescoreDone { bookSettleCheck(repo: repo, calendar: calendar) }
        return true
    }

    /// Name what keeps today unwritten, from the series the last read kept. Nothing is read here.
    private func notePendingReason(repo: Repository, calendar: Calendar) {
        let now = Date()
        let today = LevelWiring.key(from: now, calendar: calendar)
        guard !ledger.isSettled(today), let series = cachedSeries?.series,
              LevelWiring.key(from: LevelDayFreeze.levelDay(now: now, calendar: calendar), calendar: calendar) == today
        else { pendingReason = nil; return }
        let missing = LevelLedger.nightMissing(day: today, byDay: LevelWiring.byDay(repo.days), series: series,
                                               calendar: calendar, now: now)
        let settledAt = LevelLedger.wakeTime(day: today, series: series, calendar: calendar)?
            .addingTimeInterval(LevelLedger.wakeSettle)
        pendingReason = LevelLedger.pendingReason(missing, settledAt: settledAt)
    }

    /// Book one reload for `seconds` from now. Only one is ever booked at a time: a booking EARLIER than the
    /// one standing replaces it; a later one is dropped (the earlier reload books again when it runs).
    private func scheduleRetry(repo: Repository, after seconds: TimeInterval = TimeInterval(LevelBarModel.retrySeconds)) {
        let at = Date().addingTimeInterval(seconds)
        if retryTask != nil, let booked = retryAt, booked <= at { return }
        retryTask?.cancel()
        retryAt = at
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Swift.max(seconds, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.retryAt = nil
            await self.reload(repo: repo)
        }
    }

    /// THE LEVEL DAY IS LOOKED AT AGAIN WHEN IT BECOMES WRITABLE. If it is still unwritten at the end of a
    /// load, one reload is booked for the earlier of its wake + `wakeSettle` and its deadline (capped at
    /// `LevelLedger.maxSettleCheckDelay`, re-booked by every load). Without it nothing reloaded at either
    /// moment, and a night that had landed stayed pending until some other refresh came along.
    private func bookSettleCheck(repo: Repository, calendar: Calendar) {
        let now = Date()
        let levelKey = LevelWiring.key(from: LevelDayFreeze.levelDay(now: now, calendar: calendar), calendar: calendar)
        guard !ledger.isSettled(levelKey), let series = cachedSeries?.series else {
            levelDayWakeSettledAt = nil
            return
        }
        levelDayWakeSettledAt = LevelLedger.wakeTime(day: levelKey, series: series, calendar: calendar)?
            .addingTimeInterval(LevelLedger.wakeSettle)
        guard let at = LevelLedger.nextSettleCheck(day: levelKey, series: series,
                                                   beganAt: LevelDayFreeze.beganAt(levelKey),
                                                   calendar: calendar, now: now) else { return }
        scheduleRetry(repo: repo, after: LevelLedger.settleCheckDelay(at: at, now: now))
    }

    /// Write every day that is due and not yet in the ledger, oldest first.
    ///
    /// THE FIRST RUN WRITES THE PAST. Days from before the ledger existed are scored once, now, with the
    /// engine and baselines as they stand, marked `backfilled` — and never again. After that the walk
    /// starts after the span the ledger knows to be settled end to end, so it only finds the days the app
    /// was not opened on, and today once its night is in — a few days per load, not eight hundred.
    ///
    /// THE STORE IS READ AFTER THE AWAITS, NOT BEFORE. The day rows are taken fresh after every await, so a
    /// day is never written from a snapshot older than the sync that just finished — and a walk that finds
    /// the store being written again stops, keeps what it has written, and looks again later.
    private func settlePending(repo: Repository, calendar: Calendar, generation gen: Int) async {
        let now = Date()
        let levelDate = LevelDayFreeze.levelDay(now: now, calendar: calendar)
        let levelKey = LevelWiring.key(from: levelDate, calendar: calendar)

        // A NEW RECIPE EPOCH EMPTIES THE LEDGER ONCE, and freezes the baselines again from the re-scored
        // history in the same step. Devices that ran the ledger before the nightly re-score had already
        // backfilled from the old figures; nothing else would ever have replaced those days.
        if ledger.isWritable, ledger.epoch < LevelLedger.currentEpoch {
            let full = await readSeries(repo: repo, backfill: true)
            guard gen == generation else { return }
            guard !dataInFlight() else { scheduleRetry(repo: repo); return }
            let rows = repo.days
            ledger.adoptCurrentEpochIfNeeded(rescoreDone: true) {
                _ = LevelBaselineStore.refreeze(history: LevelWiring.baselineHistory(days: rows, series: full,
                                                                                    calendar: calendar))
            }
            UserDefaults.standard.removeObject(forKey: Self.retiredResetKey)
            // An epoch reset already re-scores everything; a pending import request is covered by it.
            UserDefaults.standard.removeObject(forKey: LevelLedger.rescoreRequestedKey)
        }
        // IMPORTED HISTORY (see `LevelLedger.rescoreRequestedKey`): the same re-freeze + re-walk, once.
        if ledger.isWritable, LevelLedger.isRescoreRequested() {
            cachedSeries = nil   // the import wrote series the cache key does not see
            let full = await readSeries(repo: repo, backfill: true)
            guard gen == generation else { return }
            guard !dataInFlight() else { scheduleRetry(repo: repo); return }
            let rows = repo.days
            _ = LevelBaselineStore.refreeze(history: LevelWiring.baselineHistory(days: rows, series: full,
                                                                                calendar: calendar))
            ledger.resetAll(epoch: LevelLedger.currentEpoch)
            UserDefaults.standard.removeObject(forKey: LevelLedger.rescoreRequestedKey)
        }
        guard ledger.isWritable else { return }
        guard await rewriteCorrectedNights(repo: repo, calendar: calendar, levelKey: levelKey, now: now,
                                           generation: gen) else { return }

        var days = repo.days
        guard let firstKey = days.lazy.map(\.day).min(),
              let firstDate = LevelWiring.date(from: firstKey, calendar: calendar) else { return }
        let backfilling = !ledger.hasBackfilled
        let floor = calendar.date(byAdding: .day, value: -(LevelLedger.maxDays - 1), to: levelDate) ?? levelDate
        let start = Swift.max(firstDate, floor)
        var cursor = start
        // Where the settled span this walk leaves behind begins: the old span's start when the walk
        // carries on from it, this walk's own start when it begins afresh (first run, or older history
        // arrived since).
        var spanFrom = LevelWiring.key(from: start, calendar: calendar)
        if !backfilling, let span = ledger.settledSpan, span.from <= spanFrom,
           let through = LevelWiring.date(from: span.through, calendar: calendar),
           let next = calendar.date(byAdding: .day, value: 1, to: through) {
            spanFrom = span.from
            if next > cursor { cursor = next }
        }
        guard cursor <= levelDate else {
            if backfilling { ledger.markBackfilled() }
            return
        }

        var series = await readSeries(repo: repo, backfill: backfilling)
        guard gen == generation else { return }
        guard !dataInFlight() else { scheduleRetry(repo: repo); return }
        days = repo.days
        var seenRefresh = repo.refreshSeq
        var seenWorkouts = repo.workoutsSeq
        var byDay = LevelWiring.byDay(days)
        var newestRow = days.lazy.map(\.day).max()
        let lastPass = IntelligenceEngine.lastCompletedAnalysisAt
        // THE BASELINES ARE RESOLVED ONLY WHEN A DAY IS ACTUALLY SCORED, and once per load. Resolving
        // them derives every metric that is not frozen yet from the whole history — synchronous, on the
        // main actor — and it used to run on every refresh whether or not there was a day to score.
        var baselines: [LevelMetric: Baseline]?

        var batch: [LevelSettlement] = []
        var settledThrough: String?
        var unbroken = true
        var since = 0
        // The forty-day commits below stay in memory (PERF: each used to rewrite the whole ledger file);
        // the file is written once when the walk ends — completed, handed to a retry, or superseded —
        // by the final commit / markSettled / markBackfilled when they save, else by this flush.
        defer { ledger.flush() }
        while cursor <= levelDate {
            let key = LevelWiring.key(from: cursor, calendar: calendar)
            var settled = ledger.isSettled(key)
            if !settled {
                let beganAt = LevelDayFreeze.beganAt(key)
                let deadline = LevelLedger.deadline(day: key, beganAt: beganAt, calendar: calendar)
                let due = LevelLedger.deadlinePassed(day: key, levelDay: levelKey, now: now, calendar: calendar,
                                                     beganAt: beganAt, lastCompletedPass: lastPass)
                let mayClose = LevelLedger.absentNightMayClose(hasRow: byDay[key] != nil, newestRowDay: newestRow,
                                                              day: key, deadline: deadline, now: now)
                let ready = LevelLedger.isReady(day: key, byDay: byDay, series: series, calendar: calendar, now: now)
                if ready || (due && mayClose) {
                    if baselines == nil {
                        baselines = LevelBaselineStore.resolve {
                            LevelWiring.baselineHistory(days: days, series: series, calendar: calendar)
                        }
                    }
                    if let s = LevelLedger.settle(day: key, byDay: byDay, series: series,
                                                  baselines: baselines ?? LevelBaselines.table,
                                                  calendar: calendar, deadlinePassed: due,
                                                  backfilled: backfilling && key < levelKey, now: now,
                                                  absentNightMayClose: mayClose) {
                        batch.append(s)
                        settled = true
                    }
                }
            }
            if !settled {
                unbroken = false
            } else if unbroken {
                settledThrough = key
            }

            // A LONG BACKFILL LETS THE SCREEN DRAW. Two years of days scored as one uninterrupted stretch on
            // the main actor is what a hang looks like from outside — so every forty days what is done is
            // written, the screen gets a turn, and the walk carries on from fresh rows.
            since += 1
            if since >= 40 {
                since = 0
                ledger.commit(batch, persist: false)
                batch = []
                await Task.yield()
                guard gen == generation else { return }
                if dataInFlight() {
                    if let t = settledThrough { ledger.markSettled(from: spanFrom, through: t) }
                    scheduleRetry(repo: repo)
                    return
                }
                // New data since the walk began: the rows AND the series are read again. The refresh
                // counters say so; a row count or the last row does not (a cloud rewrite changes neither).
                if repo.refreshSeq != seenRefresh || repo.workoutsSeq != seenWorkouts {
                    series = await readSeries(repo: repo, backfill: backfilling)
                    guard gen == generation else { return }
                    guard !dataInFlight() else { scheduleRetry(repo: repo); return }
                    days = repo.days
                    seenRefresh = repo.refreshSeq
                    seenWorkouts = repo.workoutsSeq
                    byDay = LevelWiring.byDay(days)
                    newestRow = days.lazy.map(\.day).max()
                }
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        ledger.commit(batch)
        if let t = settledThrough { ledger.markSettled(from: spanFrom, through: t) }
        if backfilling { ledger.markBackfilled() }
    }

    /// A NIGHT THE WEARER CORRECTED REACHES THE LEVEL. Its day is scored again with the same formula and scale,
    /// and so are the written days after it whose seven-day means contain it. False when the store is being
    /// written or a newer load took over: the caller stops and the retry looks again.
    private func rewriteCorrectedNights(repo: Repository, calendar: Calendar, levelKey: String, now: Date,
                                        generation gen: Int) async -> Bool {
        let edited = await repo.editedNightDays(days: LevelLedger.correctionDays + 1)
        guard gen == generation else { return false }
        guard !ledger.daysToCorrect(levelDay: levelKey, byDay: LevelWiring.byDay(repo.days), edited: edited,
                                    calendar: calendar).isEmpty else { return true }
        let series = await readSeries(repo: repo, backfill: false)
        guard gen == generation else { return false }
        guard !dataInFlight() else { scheduleRetry(repo: repo); return false }
        let days = repo.days
        let byDay = LevelWiring.byDay(days)
        var again = Set<String>()
        for day in ledger.daysToCorrect(levelDay: levelKey, byDay: byDay, edited: edited, calendar: calendar) {
            // Times just corrected to a few minutes ago: written once that night is really over.
            if let wake = LevelLedger.wakeTime(day: day, series: series, calendar: calendar) {
                let settledAt = wake.addingTimeInterval(LevelLedger.wakeSettle)
                if now < settledAt {
                    scheduleRetry(repo: repo, after: settledAt.timeIntervalSince(now) + LevelLedger.settleCheckSlack)
                    continue
                }
            }
            for ahead in 0..<LevelEngine.rollingDays {
                guard let key = LevelWiring.shift(day, ahead, calendar), key <= levelKey else { break }
                if ahead == 0 || ledger.entry(key) != nil { again.insert(key) }
            }
        }
        guard !again.isEmpty else { return true }
        let baselines = LevelBaselineStore.resolve {
            LevelWiring.baselineHistory(days: days, series: series, calendar: calendar)
        }
        let rewritten: [FrozenLevel] = again.sorted().compactMap { key in
            guard case .level(let level)? = LevelLedger.settle(
                day: key, byDay: byDay, series: series, baselines: baselines, calendar: calendar,
                deadlinePassed: true, backfilled: ledger.entry(key)?.backfilled ?? false, now: now) else { return nil }
            return level
        }
        ledger.replace(rewritten)
        return true
    }

    /// The snapshot the strip draws — every figure in it read from the ledger.
    private func publish(calendar: Calendar) {
        let now = Date()
        let levelKey = LevelWiring.key(from: LevelDayFreeze.levelDay(now: now, calendar: calendar), calendar: calendar)
        // THE DAY WHOSE LEVEL IS CURRENT, if it is written. If its night has not landed yet, the last
        // written day stays up — marked pending, so nothing presents it as today's.
        //
        // THE STAND-IN IS PICKED ONCE PER LEVEL DAY AND THEN HELD (`LevelDayFreeze.standIn`). Reading
        // "the newest written day" afresh on every load is what moved the morning's headline more than
        // once before today's own level arrived: the ledger keeps gaining days through the morning, and
        // every one of them newer than the last stand-in became a new number on the strip.
        let today = ledger.entry(levelKey)
        let shown = today ?? LevelDayFreeze.standIn(levelDay: levelKey, ledger: ledger)

        // The comparisons are measured from the day SHOWN, and are ledger values too: a delta compares a
        // written level with written levels, never with a live recomputation.
        let base = shown?.day ?? levelKey
        // PERF: assigned only when changed. Every publish re-renders each observer (Home, the shell).
        let nextMissing = shown?.missingInputs ?? []
        if nextMissing != missing { missing = nextMissing }
        if shownDay != shown?.day { shownDay = shown?.day }
        func written(_ delta: Int) -> FrozenLevel? {
            LevelWiring.shift(base, delta, calendar).flatMap { ledger.entry($0) }
        }
        /// The mean level over the `span` days before `base`, or nil when fewer than `need` are written.
        func mean(over span: Int, need: Int) -> Double? {
            let levels = (1...span).compactMap { written(-$0)?.level }
            guard levels.count >= need else { return nil }
            return levels.reduce(0, +) / Double(levels.count)
        }
        let nextTrend = LevelTrendSnapshot(
            now: shown?.breakdown,
            threeDaysAgo: written(-3)?.breakdown,
            monthAgo: written(-30)?.breakdown,
            // A week back, or the day beside it when that one was never written.
            weekAgo: (written(-7) ?? written(-8) ?? written(-6))?.breakdown,
            threeDayMean: mean(over: 3, need: 2),
            monthMean: mean(over: 30, need: 10),
            yesterdayLevel: written(-1)?.level,
            drivers: shown?.drivers ?? [:],
            // PENDING UNTIL IT IS TODAY'S: the current day's entry is missing, OR the current day is not
            // today — before the morning flow the level day is yesterday, and its entry, written or not,
            // is not this morning's number.
            pendingToday: LevelDayFreeze.isPendingToday(ledger: ledger, now: now, calendar: calendar),
            levers: levers,
            pendingReason: pendingReason
        )
        if nextTrend != trend { trend = nextTrend }
        publishBests(through: base, calendar: calendar)
        #if os(iOS)
        // THE HOME-SCREEN LEVEL TILE READS WHAT THIS PUBLISHED, and nothing else: the same shown day, the
        // same day before it, both ledger entries. Sent from here rather than from a widget-side read so
        // there is one resolution of "which day's level is current" — and it goes out on every publish,
        // including the ones where there is no level at all, because "not scored yet" is a state the tile
        // has to be told about (see `WidgetSnapshot.levelPublishedAt`). The write itself is deduped and
        // costs nothing when the level has not moved.
        WidgetSnapshot.publishLevel(shown: shown, previous: written(-1))
        #endif
    }

    /// The two personal-best lines (all time, last 30 days), straight from the ledger, on every publish:
    /// fixed whatever span the sheet shows. Assigned only when changed.
    private func publishBests(through end: String, calendar: Calendar) {
        let start30 = LevelWiring.shift(end, -29, calendar) ?? end
        var all: [LevelPart: Double] = [:]
        var recent: [LevelPart: Double] = [:]
        for entry in ledger.entries(from: "0000-01-01", through: end) {
            let isRecent = entry.day >= start30
            for part in entry.parts {
                guard let score = part.score, score.isFinite else { continue }
                all[part.part] = Swift.max(all[part.part] ?? 0, score)
                if isRecent { recent[part.part] = Swift.max(recent[part.part] ?? 0, score) }
            }
        }
        if all != partBestsAll { partBestsAll = all }
        if recent != partBests30 { partBests30 = recent }
    }

    /// Every written day over `spanDays`, for the timeline — straight from the ledger.
    ///
    /// NOTHING IS SCORED HERE. The timeline used to run the formula over every day of the span against
    /// today's store, which is exactly how a past day came to read differently from what it had shown.
    func loadHistory(repo: Repository, spanDays: Int) async {
        // No `loadingHistory` toggle: the rebuild is synchronous, so it only ever published twice for nothing.
        historySpan = spanDays
        rebuildHistory(spanDays: spanDays, calendar: Calendar.current)
    }

    private func rebuildHistory(spanDays: Int, calendar: Calendar) {
        // The curve ends on the day the headline shows, so its last point IS the headline — which means
        // the SAME held stand-in the headline uses while the level day is unwritten, not a fresh read of
        // the newest written day.
        let levelKey = LevelWiring.key(from: LevelDayFreeze.levelDay(calendar: calendar), calendar: calendar)
        let end = ledger.entry(levelKey)?.day
            ?? LevelDayFreeze.standIn(levelDay: levelKey, ledger: ledger)?.day
            ?? levelKey
        let start = LevelWiring.shift(end, -(Swift.max(spanDays, 1) - 1), calendar) ?? end
        let out: [LevelPoint] = ledger.entries(from: start, through: end).map { entry in
            var parts: [LevelPart: Double] = [:]
            for part in entry.parts {
                if let score = part.score { parts[part.part] = score }
            }
            return LevelPoint(day: entry.day, level: entry.level, parts: parts)
        }
        // PERF: only when changed. `historySpan` stays set once the sheet has opened, so every later load
        // rebuilds; an unchanged republish re-rendered Home's pentagon each time.
        if out != history { history = out }
        // The best each part has reached over the span just drawn. Taken from the SAME entries rather than
        // from a separate read: a personal best that disagreed with the curve under it would be worse
        // than no best at all.
        var best: [LevelPart: Double] = [:]
        for point in out {
            for (part, score) in point.parts {
                best[part] = Swift.max(best[part] ?? 0, score)
            }
        }
        if best != partBests { partBests = best }
    }

    /// ONE READ PER SERIES, for the whole span — see the note in `LevelWiring`.
    ///
    /// A BACKFILL READS AS FAR BACK AS IT SCORES. The day-to-day windows (meditation 180 days, bed times
    /// and daytime calm 400) are plenty for the last few days, but a backfill scores 800, and every day
    /// past those windows used to be scored with no meditation, no regularity and no calm at all. So a
    /// backfill reads the ledger's whole span plus the 28 days the longest window looks back.
    private func readSeries(repo: Repository, backfill: Bool) async -> LevelSeries {
        let width = backfill ? LevelLedger.maxDays + LevelEngine.meditationWindowDays : 0
        let key = "\(repo.refreshSeq)|\(repo.workoutsSeq)|\(repo.days.count)|\(LevelWiring.key(from: Date()))"
        if let cached = cachedSeries, cached.key == key, cached.width >= width { return cached.series }
        let series = await readSeriesUncached(repo: repo, width: width)
        cachedSeries = (key, width, series)
        return series
    }

    /// `width` 0 reads the day-to-day windows; anything larger reads at least that many days of each.
    private func readSeriesUncached(repo: Repository, width: Int) async -> LevelSeries {
        // NOOP's own training-based estimate first; the older weekly HR-ratio / non-exercise figure only
        // where there is none.
        var vo2 = await repo.series(key: Repository.noopVo2Key, source: "\(repo.deviceId)-noop", fullHistory: true)
        if vo2.isEmpty {
            vo2 = await repo.series(key: "vo2max_est", source: "\(repo.deviceId)-noop", fullHistory: true)
        }
        vo2.sort { $0.day < $1.day }
        let strength = await repo.series(key: StrengthIndex.key, source: "lifting", fullHistory: true)
            .sorted { $0.day < $1.day }

        var muscle: [String: Double] = [:]
        for group in MuscleGroup.allCases {
            let rows = await repo.series(key: group.volumeKey, source: "lifting", fullHistory: true)
            for row in rows { muscle[row.day, default: 0] += row.value }
        }

        // The level reads a 28-day share and baselines nothing off meditation, so it asks for months
        // rather than the whole log — the Focus card is the surface that wants the lifetime figure.
        let meditation = await repo.meditationMinutesByDay(days: Swift.max(180, width))
        let timings = await repo.sleepTimingsByDay(days: Swift.max(400, width))
        var calm: [String: Double] = [:]
        if width > StressDailyLog.lookbackDays {
            let rows = await repo.series(key: StressDailyLog.daytimeRmssdKey, source: StressDailyLog.source,
                                         days: width)
            for row in rows { calm[row.day] = row.value }
        } else {
            calm = await repo.bankedDaytimeRmssd()
        }

        let editedNights = await repo.editedNightDays(days: Swift.max(60, width))
        let rows = await repo.workoutRows()
        let hrMax = StrainScorer.robustObservedHRmax(workoutPeaks: rows.compactMap { $0.maxHr.map(Double.init) })
        let cardio = LevelWiring.cardioByDay(rows, hrMax: hrMax)
        // The days that HAD lifting, not the index rows (those run on to the day of the import).
        let lastLift = muscle.keys.max() ?? strength.last?.day
        if lastLiftingDataDay != lastLift { lastLiftingDataDay = lastLift }
        return LevelSeries(vo2max: vo2, muscleByDay: muscle, meditation: meditation,
                           sleepTimings: timings, daytimeRmssd: calm, strengthIndex: strength,
                           cardioByDay: cardio, editedNightDays: editedNights)
    }

}

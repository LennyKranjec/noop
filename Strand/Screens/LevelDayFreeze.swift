import Foundation
import StrandAnalytics

// LevelDayFreeze.swift — the day's level, set at 06:40 and held.
//
// The level used to be recomputed on every refresh from whatever the day had accumulated so far: steps
// that start at zero, stress minutes that pile up through the afternoon, a workout logged at six. So
// the number the wearer woke to was not the number they went to bed with, and neither was a verdict on
// anything — it drifted with the clock. A level that moves every time you look at it is a live meter,
// and a live meter is not a level.
//
// SO A DAY HAS ONE LEVEL. It is computed for the day once the day begins at 06:40 — the same moment
// the morning briefing speaks — and then frozen until 06:40 the next morning.
//
// WHAT IT IS COMPUTED FROM is the part that makes freezing it honest rather than merely static. At 06:40
// the day's own activity has barely begun: a step count of 300 would hit the step penalty in full and
// lock it in for the next twenty-four hours. So the day's level reads the NIGHT that ended this morning
// (sleep, HRV, resting HR, breathing) and the activity of the last COMPLETE day (steps, stress,
// meditation, training). Both are finished facts by 06:40, which is what lets the number stand all day.
//
// BEFORE THE DAY'S DATA HAS ARRIVED IT IS NOT FROZEN. A strap that has not synced the night, or a cloud
// that has not scored it, leaves nothing to compute this morning's half from; freezing then would hold
// an empty verdict all day. The last settled level stays up — marked as still pending — until the night
// lands, and the day is written to the ledger then (see `LevelLedger` for what "landed" means, and for the
// 14:00 deadline after which a night that never fully arrived is written down as it stands).
//
// EVERY DAY IS KEPT, NOT ONLY THE CURRENT ONE. This used to hold a single frozen day and recompute every
// other one — yesterday, three days ago, the month, the whole timeline — live from whatever the store
// held now. Late syncs, cloud rewrites and baselines freezing later all moved those past levels, so
// yesterday's number could rise after the fact. Every past figure now comes from `LevelLedger`, written
// once per day and never again.

/// The day's level, as stored.
///
/// A Codable mirror of `LevelBreakdown` rather than the type itself: the analytics package is shared
/// with the Kotlin twin and its types stay plain, while persistence is the app's concern.
///
/// EVERY DOUBLE IS FINITE BY CONSTRUCTION. JSON has no NaN or infinity, and a VO₂max or strength input
/// that divided by zero used to make the whole record fail to encode — silently, under a `try?` — so the
/// day was never stored and was recomputed, differently, on every refresh. The initialiser cleans every
/// figure before it is kept, so what reaches the encoder always encodes.
struct FrozenLevel: Codable, Equatable {
    struct Part: Codable, Equatable {
        let part: LevelPart
        let score: Double?
        let effectiveWeight: Double
    }

    /// The day this level is FOR.
    let day: String
    let parts: [Part]
    let raw: Double
    let stepPenalty: Double
    let level: Double
    let coverage: Double
    let drivers: [LevelPart: LevelDriver]
    /// The inputs the level was computed without, as `LevelMissingInput` raw values.
    let missing: [String]
    /// Written at the deadline with the night only partly in — see `LevelLedger`.
    let partial: Bool
    /// Written by the one-off backfill of days from before the ledger existed, rather than on the day.
    let backfilled: Bool
    let computedAt: Date
    /// The figures of the day's own night as they stood when this was written. Nil for days written before
    /// they were kept. A corrected night is recognised by them (`LevelLedger.nightMoved`).
    let night: NightFigures?

    struct NightFigures: Codable, Equatable {
        var totalSleepMin: Double?
        var deepMin: Double?
        var remMin: Double?
        var hrv: Double?
        var restingHr: Double?

        init(totalSleepMin: Double?, deepMin: Double?, remMin: Double?, hrv: Double?, restingHr: Double?) {
            self.totalSleepMin = FrozenLevel.finite(totalSleepMin)
            self.deepMin = FrozenLevel.finite(deepMin)
            self.remMin = FrozenLevel.finite(remMin)
            self.hrv = FrozenLevel.finite(hrv)
            self.restingHr = FrozenLevel.finite(restingHr)
        }
    }

    init(day: String, breakdown: LevelBreakdown, drivers: [LevelPart: LevelDriver],
         missing: [LevelMissingInput] = [], partial: Bool = false, backfilled: Bool = false,
         computedAt: Date = Date(), night: NightFigures? = nil) {
        self.day = day
        self.night = night
        let parts = breakdown.components.map {
            Part(part: $0.part, score: Self.finite($0.score), effectiveWeight: Self.finite($0.effectiveWeight) ?? 0)
        }
        self.parts = parts
        let stepPenalty = Self.finite(breakdown.stepPenalty) ?? 1
        self.stepPenalty = stepPenalty
        self.coverage = Self.finite(breakdown.coverage) ?? 0
        if let level = Self.finite(breakdown.level), let raw = Self.finite(breakdown.raw) {
            self.raw = raw
            self.level = level
        } else {
            // A LEVEL THAT CAME OUT NOT-A-NUMBER is rebuilt from the parts that are numbers, their weights
            // shared out again over just those — the same arithmetic the engine does for a missing part.
            let scored = parts.filter { $0.score != nil && $0.effectiveWeight > 0 }
            let weight = scored.reduce(0) { $0 + $1.effectiveWeight }
            let sum = scored.reduce(0) { $0 + ($1.score ?? 0) * $1.effectiveWeight }
            let raw = weight > 0 ? sum / weight : 0
            self.raw = raw
            self.level = LevelEngine.afterSteps(raw: raw, multiplier: stepPenalty)
        }
        self.drivers = drivers
        self.missing = missing.map(\.rawValue)
        self.partial = partial
        self.backfilled = backfilled
        self.computedAt = computedAt
    }

    private enum CodingKeys: String, CodingKey {
        case day, parts, raw, stepPenalty, level, coverage, drivers, missing, partial, backfilled, computedAt
        case night
    }

    /// Reads the v3 single-day record too, which had none of the ledger's fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        parts = try c.decode([Part].self, forKey: .parts)
        raw = try c.decode(Double.self, forKey: .raw)
        stepPenalty = try c.decode(Double.self, forKey: .stepPenalty)
        level = try c.decode(Double.self, forKey: .level)
        coverage = try c.decode(Double.self, forKey: .coverage)
        drivers = try c.decode([LevelPart: LevelDriver].self, forKey: .drivers)
        missing = try c.decodeIfPresent([String].self, forKey: .missing) ?? []
        partial = try c.decodeIfPresent(Bool.self, forKey: .partial) ?? false
        backfilled = try c.decodeIfPresent(Bool.self, forKey: .backfilled) ?? false
        computedAt = try c.decodeIfPresent(Date.self, forKey: .computedAt) ?? Date(timeIntervalSince1970: 0)
        night = (try? c.decodeIfPresent(NightFigures.self, forKey: .night)) ?? nil
    }

    var breakdown: LevelBreakdown {
        LevelBreakdown(
            components: parts.map {
                LevelComponent(part: $0.part, score: $0.score, effectiveWeight: $0.effectiveWeight)
            },
            raw: raw, stepPenalty: stepPenalty, level: level, coverage: coverage)
    }

    var missingInputs: [LevelMissingInput] { missing.compactMap(LevelMissingInput.init(rawValue:)) }

    static func finite(_ x: Double?) -> Double? {
        guard let x, x.isFinite else { return nil }
        return x
    }
}

// THE DAY NOW TURNS WHEN THE WEARER OPENS THE APP, not at 06:40. The first open of a day runs the morning
// flow — the dream, the questions, the daily brief — and the brief is where the day's level is computed
// and frozen, so the number is set at the moment it is first looked at, from a night that has had time to
// sync. Until then the level shown is the last settled day's. An open before 04:00 is still the night before and
// does not count as the morning. On macOS, which has no morning flow, the first time the app comes to the
// front after 04:00 turns the day.

enum LevelDayFreeze {

    /// Before this hour an open is still last night, not this morning.
    static let earliestHour = 4

    /// The day the morning flow last ran for — the day whose level is current.
    private static let briefDayKey = "level.briefDay.v1"

    /// The day whose morning flow was gone through to its last page. A flow that was only STARTED is still
    /// owed: it used to count as done the moment it was put up, so one that iOS took down again (the app
    /// woken in the background, another full-screen page, the app closed) was gone for the whole day.
    private static let finishedDayKey = "level.briefFinishedDay.v1"

    /// When the morning flow began, by day — the day's deadline is measured from it (see `LevelLedger`).
    private static let beganAtKey = "level.beganAt.v1"

    /// How many days of begin times are kept. Only a day not yet written ever needs its own.
    private static let beganAtKept = 21

    /// The single frozen day the level used to keep, before the ledger. Read once, to carry it over.
    static let legacyKey = "level.frozenDay.v3"

    /// The day whose level is current at `now`: today once this morning's flow has run, yesterday before.
    static func levelDay(now: Date = Date(), calendar: Calendar = .current,
                         _ d: UserDefaults = .standard) -> Date {
        let start = calendar.startOfDay(for: now)
        let today = LevelWiring.key(from: start, calendar: calendar)
        return d.string(forKey: briefDayKey) == today
            ? start : (calendar.date(byAdding: .day, value: -1, to: start) ?? start)
    }

    /// Whether this morning's flow is still to come: past 04:00 and not yet BEGUN today.
    static func morningDue(now: Date = Date(), calendar: Calendar = .current,
                           _ d: UserDefaults = .standard) -> Bool {
        guard calendar.component(.hour, from: now) >= earliestHour else { return false }
        return d.string(forKey: briefDayKey) != LevelWiring.key(from: now, calendar: calendar)
    }

    /// Whether the morning flow is to be put up: past 04:00 and not yet gone through to its end today.
    static func morningFlowOwed(now: Date = Date(), calendar: Calendar = .current,
                                _ d: UserDefaults = .standard) -> Bool {
        guard calendar.component(.hour, from: now) >= earliestHour else { return false }
        return d.string(forKey: finishedDayKey) != LevelWiring.key(from: now, calendar: calendar)
    }

    /// Mark the flow that was put up at `presentedAt` as gone through.
    static func finishMorningFlow(presentedAt: Date, calendar: Calendar = .current,
                                  _ d: UserDefaults = .standard) {
        d.set(LevelWiring.key(from: presentedAt, calendar: calendar), forKey: finishedDayKey)
    }

    /// Mark this morning's flow as begun: from here on the level shown is today's.
    ///
    /// `now` IS WHEN THE FLOW WAS PRESENTED, not when this line happens to run: a flow put up at 23:59
    /// whose task starts after midnight would otherwise begin the NEXT day. And the same 04:00 rule as
    /// `morningDue` is kept here, so no caller can begin a day in the small hours of the night before.
    static func beginDay(now: Date = Date(), calendar: Calendar = .current, _ d: UserDefaults = .standard) {
        guard calendar.component(.hour, from: now) >= earliestHour else { return }
        let day = LevelWiring.key(from: now, calendar: calendar)
        d.set(day, forKey: briefDayKey)
        // The FIRST begin of a day is the one its deadline counts from.
        var began = d.dictionary(forKey: beganAtKey) as? [String: Double] ?? [:]
        guard began[day] == nil else { return }
        began[day] = now.timeIntervalSince1970
        if began.count > beganAtKept {
            for old in began.keys.sorted().prefix(began.count - beganAtKept) { began[old] = nil }
        }
        d.set(began, forKey: beganAtKey)
    }

    /// When the morning flow began on `day`, or nil when it never ran that day.
    static func beganAt(_ day: String, _ d: UserDefaults = .standard) -> Date? {
        guard let t = (d.dictionary(forKey: beganAtKey) as? [String: Double])?[day] else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    /// Which day's written level stood in for a level day while that day had none, by level day.
    private static let standInKey = "level.standIn.v1"

    /// How many level days of stand-ins are kept. Only the current one is ever read.
    private static let standInKept = 7

    /// The written level that stands in for `levelDay` while that day has none: the newest day written
    /// before it, CHOSEN ONCE AND THEN HELD for the rest of that level day.
    ///
    /// WHY IT IS HELD, AND WHAT MOVED WITHOUT IT. Every day in the ledger is immutable, but "the newest
    /// day written" is not. The ledger legitimately gains days through the morning: yesterday is written
    /// at its deadline only once an analysis pass has completed after it (`LevelLedger.deadlinePassed`),
    /// and that pass is usually this morning's sync — and any older day the app was not opened on lands
    /// in the same walk, which commits in batches and can stop part-way and carry on later. Reading the
    /// newest written day afresh on every load therefore stepped the headline through two or three
    /// different frozen days before today's own level had even arrived, and each step re-ran the count-up.
    /// So the first stand-in picked for a level day is written down here and kept: the number moves
    /// exactly once, when the level day's OWN entry lands, and that one move is the marked
    /// provisional → committed transition (`isPendingToday`).
    ///
    /// KEPT ON DISK, not in memory, so a relaunch mid-morning holds the same stand-in.
    ///
    /// Nil until there is a written day before `levelDay` to hold — then the headline is "–", which is
    /// the honest answer and not a number that will move.
    static func standIn(levelDay: String, ledger: LevelLedger, _ d: UserDefaults = .standard) -> FrozenLevel? {
        var held = d.dictionary(forKey: standInKey) as? [String: String] ?? [:]
        if let day = held[levelDay], day < levelDay, let entry = ledger.entry(day) { return entry }
        // Nothing held yet, or what was held is gone (a new recipe epoch emptied the ledger): pick again.
        guard let entry = ledger.latest(onOrBefore: levelDay), entry.day < levelDay else { return nil }
        held[levelDay] = entry.day
        if held.count > standInKept {
            for old in held.keys.sorted().prefix(held.count - standInKept) { held[old] = nil }
        }
        d.set(held, forKey: standInKey)
        return entry
    }

    /// Whether what the strip shows is NOT today's level: the current day's entry is not written yet, or
    /// the current day is not today on the calendar because this morning's flow has not run — before it,
    /// the level day is yesterday, and yesterday's entry is not this morning's number.
    static func isPendingToday(ledger: LevelLedger, now: Date = Date(), calendar: Calendar = .current,
                               _ d: UserDefaults = .standard) -> Bool {
        let levelKey = LevelWiring.key(from: levelDay(now: now, calendar: calendar, d), calendar: calendar)
        return ledger.entry(levelKey) == nil || levelKey != LevelWiring.key(from: now, calendar: calendar)
    }
}

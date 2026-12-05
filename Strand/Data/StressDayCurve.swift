import Foundation
import StrandAnalytics

/// Scores today's stress for the surfaces that draw it, and does it as rarely as it can get away with.
///
/// Swift twin of the Kotlin `StressWidgetProducer`, and the same reasoning governs both.
///
/// THE GATE IS THE POINT. Scoring a day means reading today's heart rate, R-R and gravity, three reads
/// bounded at 200 000 rows each, which is the work the Stress screen does when you open it. The screen
/// does that once, on a deliberate act. A widget producer runs on the publish path, which fires when
/// the app becomes active and after every Health sync, so nothing is read until `Repository`'s cheap
/// heart-rate fingerprint — a COUNT and a MAX over an indexed column — says today's heart rate actually
/// moved. A publish that changed nothing costs that one query and reuses the previous curve.
///
/// SCORING MODE. Always the `.dayRelative` default, never the opt-in personal-baseline lens. Resolving
/// that mode reads fourteen trailing days of heart rate to decide whether enough worn history exists,
/// which the screen can afford on demand and a publish path cannot. Stated plainly because it is
/// user-visible: with the personal-baseline toggle on, the widget shows the default lens while the
/// screen shows the refined one, so the two can differ.
enum StressDayCurve {

    /// What the last scoring saw and produced, swapped in as ONE value.
    ///
    /// Separate fields could tear: a second call arriving between two assignments would read one
    /// call's fingerprint beside another's result and serve a curve for a day it was not scored
    /// against. Both callers are `@MainActor` today, so the window is narrow, but an immutable holder
    /// closes it for free.
    private struct Memo {
        let count: Int
        let maxTs: Int
        let day: Int
        let result: DaytimeStress.Result
        /// When this curve was last scored OR confirmed unchanged by the fingerprint — what
        /// `cachedToday`'s age is measured from.
        let at: Date
    }

    @MainActor private static var memo: Memo?

    /// A scoring already under way, so a second caller arriving mid-score waits for it instead of
    /// reading the same three 200 000-row ranges a second time.
    @MainActor private static var inFlight: Task<(result: DaytimeStress.Result, day: Int)?, Never>?

    /// How stale the SHARED curve may be for the surfaces that poll it (the Today stress tile, the live
    /// stress monitor): a quarter of an hour.
    static let sharedMaxAge: TimeInterval = 15 * 60

    /// Today's curve, reused without even the fingerprint query while it is younger than `maxAge`.
    ///
    /// WHY THIS EXISTS. With the strap streaming, today's heart rate changes every few seconds, so the
    /// fingerprint gate in `today` never hits: every five-minute poll re-read three 200 000-row ranges
    /// and re-scored the whole day — and the tile and the live monitor each did it on their own. The
    /// curve is HOURLY grain; a quarter-hour-old one is as good as a fresh one for both of them (the
    /// live ten-minute reading is taken separately and stays at five minutes). One cache, both readers.
    @MainActor
    static func cachedToday(repo: Repository, maxAge: TimeInterval = sharedMaxAge, now: Date = Date(),
                            calendar: Calendar = .current) async -> (result: DaytimeStress.Result, day: Int)? {
        let day = localDayNumber(now, calendar: calendar)
        if let memo, isFresh(memoDay: memo.day, at: memo.at, day: day, now: now, maxAge: maxAge) {
            return (memo.result, day)
        }
        return await today(repo: repo, now: now, calendar: calendar)
    }

    /// Whether a memo scored at `at` for `memoDay` may be served to a reader on `day` at `now` — the
    /// `cachedToday` rule, pure for the tests.
    static func isFresh(memoDay: Int, at: Date, day: Int, now: Date, maxAge: TimeInterval) -> Bool {
        memoDay == day && now.timeIntervalSince(at) < maxAge
    }

    /// Today's curve and the local day number it belongs to, or nil when it could not be scored.
    ///
    /// Nil is not "today scored nothing": it means "say nothing about stress right now", so a caller
    /// that persists this must carry forward what it already had rather than blanking. An EMPTY result
    /// with a day is the real "nothing scored today" answer.
    ///
    /// Returns the analytics `Result` rather than any one drawing's point type, because two surfaces
    /// read it: the iOS widget, which maps it into its own `StressPoint`, and the Today host card,
    /// which hands `timeline` straight to `DaytimeLoadLine`. Keeping the widget's type here would have
    /// kept this file iOS-only, and the Today card is shared with macOS.
    @MainActor
    static func today(repo: Repository, now: Date = Date(),
                      calendar: Calendar = .current) async -> (result: DaytimeStress.Result, day: Int)? {
        // ONE SCORING AT A TIME: a caller arriving while another is scoring shares its answer.
        if let inFlight { return await inFlight.value }
        let task = Task { @MainActor in await StressDayCurve.score(repo: repo, now: now, calendar: calendar) }
        inFlight = task
        let value = await task.value
        inFlight = nil
        return value
    }

    @MainActor
    private static func score(repo: Repository, now: Date,
                              calendar: Calendar) async -> (result: DaytimeStress.Result, day: Int)? {
        let startOfDay = calendar.startOfDay(for: now)
        let from = Int(startOfDay.timeIntervalSince1970)
        let to = Int(now.timeIntervalSince1970)
        let day = localDayNumber(now, calendar: calendar)

        guard let fingerprint = await repo.hrFingerprint(from: from, to: to) else { return nil }
        // Same day, same heart rate: nothing can have changed the score, so nothing is read. The day is
        // part of the check because a fingerprint that happened to match across midnight would otherwise
        // serve yesterday's curve as today's.
        if let memo, memo.day == day, memo.count == fingerprint.count, memo.maxTs == fingerprint.maxTs {
            // Confirmed unchanged NOW, so the shared cache's age restarts from here.
            self.memo = Memo(count: memo.count, maxTs: memo.maxTs, day: memo.day, result: memo.result, at: now)
            return (memo.result, day)
        }

        let hr = await repo.hrSamples(from: from, to: to, limit: 200_000)
        var scored: DaytimeStress.Result = .empty
        if hr.count >= DaytimeStress.minHourHRSamples {
            let rr = await repo.rrIntervals(from: from, to: to, limit: 200_000)
            // Wrist accelerometer for the motion gate, so an ambulatory hour reads as exertion rather
            // than as stress. Empty on hardware or imports without gravity, which degrades to no masking
            // exactly as the screen does.
            let gravity = await repo.gravitySamplesUnion(from: from, to: to, limit: 200_000)
            let tz = TimeZone.current.secondsFromGMT(for: now)
            // Scored OFF the main actor. `Repository` is `@MainActor`, so without this hop a day's worth
            // of hours would be bucketed and averaged on the main thread — and unlike the Stress screen,
            // which does this because the user asked for it and is waiting, this runs unprompted when
            // the app becomes active and after every Health sync, which is exactly when the UI is busy.
            // The Kotlin twin does NOT get this for free, which this comment used to claim. A coroutine
            // runs on whatever dispatcher it inherits, and a LaunchedEffect body inherits the main one,
            // so Android was scoring a day of samples on its UI thread until the producer was given an
            // explicit Dispatchers.Default of its own. Both sides now ask for the hop; neither is
            // handed it by its concurrency model.
            // The samples are plain value structs, so the hop retains rather than copies them.
            // The half-step display series is asked for here (`includeTimeline`), because both readers
            // draw a curve. Nothing downstream of this counts hours, so the overlap is free.
            // #2181: `runUnescalated`, not an awaited detached task. This caller is @MainActor, and
            // awaiting a task hands it the caller's priority, so the `.utility` here used to be a label
            // rather than a behaviour: the hop off the main actor was real, but the scoring then raced
            // the UI for cores at the UI's own quality of service. This runs unprompted on activation
            // and after every Health sync, exactly when the UI is busy, so it must yield.
            scored = await runUnescalated {
                DaytimeStress.analyze(hr: hr, rr: rr, gravity: gravity,
                                      tzOffsetSeconds: tz, mode: .dayRelative,
                                      includeTimeline: true)
            }
        }
        // Too little signal leaves an EMPTY result, which is a real answer about today rather than a
        // refusal: a reader should drop yesterday's line rather than keep drawing it.
        memo = Memo(count: fingerprint.count, maxTs: fingerprint.maxTs, day: day, result: scored, at: now)
        // E10: BANK the day's high-stress minutes here, where today's curve is actually (re)scored. The
        // writer existed with no caller, so the energy bank's stress spend / calm return and the
        // DayDeficits stress input always read nothing. Once per real rescore (the memo hit above returns
        // before this), REPLACING the day's row, so it is idempotent per day. Minutes are the
        // recalibrated scale's own `highStressMinutes`: for each scored hour at or above `highBandFloor`
        // (2.0), the minutes that hour was actually covered by heart rate — not a flat 60, which used to
        // let twenty minutes of wear bank a full high-stress hour for the energy bank to spend.
        // A day with no scored hour is unmeasured, not calm, so nothing is written for it.
        if !scored.scored.isEmpty {
            await repo.bankStressMinutes(day: Repository.localDayKey(now), minutes: scored.highStressMinutes)
            // Energy hand-off B: bank the day's MEASURED calm beside it, same rescore, same replace-the-row
            // rule. `calmMinutes` is nil when no hour was scored, so an unmeasured day banks nothing.
            if let calm = EnergyBank.calmMinutes(hours: scored.hours) {
                await repo.bankCalmMinutes(day: Repository.localDayKey(now), minutes: calm)
            }
            // The Level's DAYTIME CALM, banked here too (owner, 2026-12: the focus part stayed empty). It was
            // written only by the Home stress tile's own loop, so a day the tile never scrolled into view, or
            // was never opened, banked nothing, and the part needs three days in seven.
            await repo.bankDaytimeRmssd(hours: scored.hours, day: now)
        }
        // Past days that never got one, once per day and off this caller's path.
        if backfilledDay != day {
            backfilledDay = day
            Task { @MainActor in await backfillDaytimeCalm(repo: repo, now: now, calendar: calendar) }
        }
        return (scored, day)
    }

    /// The local day the daytime-calm backfill last ran on.
    @MainActor private static var backfilledDay: Int?

    /// Scores each of the last `days` days that has no daytime calm banked and banks it, so the Level's focus
    /// part does not wait a week after the bank started being written on every rescore. A day without enough
    /// heart rate, or without enough still hours carrying R-R, banks nothing, as on the live path.
    @MainActor
    static func backfillDaytimeCalm(repo: Repository, now: Date, calendar: Calendar, days: Int = 7) async {
        let banked = await repo.bankedDaytimeRmssd()
        let todayStart = calendar.startOfDay(for: now)
        for back in 1...max(1, days) {
            guard let dayStart = calendar.date(byAdding: .day, value: -back, to: todayStart),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { continue }
            if banked[Repository.localDayKey(dayStart)] != nil { continue }
            let from = Int(dayStart.timeIntervalSince1970)
            let to = Int(dayEnd.timeIntervalSince1970) - 1
            let hr = await repo.hrSamples(from: from, to: to, limit: 200_000)
            guard hr.count >= DaytimeStress.minHourHRSamples else { continue }
            let rr = await repo.rrIntervals(from: from, to: to, limit: 200_000)
            let gravity = await repo.gravitySamplesUnion(from: from, to: to, limit: 200_000)
            let tz = TimeZone.current.secondsFromGMT(for: dayStart)
            let result = await runUnescalated {
                DaytimeStress.analyze(hr: hr, rr: rr, gravity: gravity, tzOffsetSeconds: tz, mode: .dayRelative)
            }
            await repo.bankDaytimeRmssd(hours: result.hours, day: dayStart)
        }
    }

    /// Days since the epoch on the LOCAL calendar.
    ///
    /// RESTATED from `WidgetSnapshot.localDayNumber` rather than shared, because there is no module
    /// both readers can see: `WidgetSnapshot` lives in the iOS/widget sources, which the macOS app does
    /// not compile, and the widget extension links no packages, so it cannot reach this file either.
    ///
    /// The two MUST agree. The widget stores the day this returns and later compares it against
    /// `WidgetSnapshot.localDayNumber` to decide whether the stored curve is still today's, so a
    /// divergence would silently drop a valid curve. `HostedCardPrefsTests` pins them equal from the
    /// app target, which can see both.
    ///
    /// Counted by the calendar rather than by dividing by 86 400, because that arithmetic is wrong on a
    /// DST day: `Europe/London` produces one day a year whose number would equal the previous day's.
    static func localDayNumber(_ date: Date, calendar: Calendar = .current) -> Int {
        let epoch = calendar.startOfDay(for: Date(timeIntervalSince1970: 0))
        return calendar.dateComponents([.day], from: epoch,
                                       to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// Drops the memo so a test starts from a known state.
    @MainActor
    static func resetForTest() { memo = nil; inFlight = nil; backfilledDay = nil }
}

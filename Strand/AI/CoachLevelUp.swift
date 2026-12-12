import Foundation
import WhoopStore
import StrandAnalytics

// CoachLevelUp.swift — the Coach tab's Level-up button: one question, a dossier built for it.
//
// A NEW CHAT AND ONE PREPARED QUESTION: "what is the single biggest lever on my Level". An ordinary chat
// turn carries the level as one block among many, trimmed first when the request runs long. This request
// replaces that block with a DOSSIER at the top value: the level and its five parts, each part's trend
// over 7 and 30 days and personal best, its headroom and driver, the points each lever could add, what is
// missing and why, the raw drivers behind the parts, the week plan, today's Charge and Effort band, the
// wearer's routines and any Level goal.
//
// THE POINTS ARE THE APP'S. Each lever's gain is worked out here from the engine's own headroom, weights
// and step multiplier and labelled "app estimate"; the model is told to quote it and never to compute its
// own. Nothing is re-scored: every figure is read from what the ledger, the stores and the plan hold.

enum CoachLevelUp {

    /// What the transcript shows for the request.
    static var question: String { String(localized: "Level-up: what is my biggest lever?") }

    /// The chat's level block, which the dossier replaces for this one request.
    static let blockName = "the level and its formula"

    /// The brief sent in place of the visible question.
    static let instruction = """
    LEVEL-UP REQUEST. Using the LEVEL-UP DOSSIER in the context, name the single biggest lever on my Level \
    right now. Answer in my language, short, in exactly this structure:
    1. **One headline lever**: which part, and which concrete behaviour.
    2. Why, in 1-2 sentences with the key numbers and their dates.
    3. Expected effect: quote the dossier's "app estimate" in Level points and its timeframe. Never compute \
    or invent a point figure of your own.
    4. 2-3 concrete actions for today and this week that fit my routines, my time constraints and today's \
    Charge.
    5. Optionally, one runner-up lever in one line.
    You may add at most one inline chart token, for the metric behind the headline lever. Never suggest \
    anything that contradicts the week plan's guidance on a low-Charge day, and never more load, less sleep \
    or skipped recovery for points. If the Level is not scored yet, say so in one line and reason from the \
    drivers. If there is no dossier (data access is off), answer generally in the same structure, without \
    point figures, and invite me to turn data access on.
    """

    /// The dossier for the request. Reads each source once; the ledger statistics run off the main actor.
    @MainActor
    static func dossier(repo: Repository, now: Date = Date()) async -> String {
        let calendar = Calendar.current
        let todayKey = Repository.localDayKey(now)
        var s = "LEVEL-UP DOSSIER (built for this request from the app's own figures).\n"

        // The level, its parts, headroom, drivers, step multiplier, meditation and the formula: the chat's
        // own level section, so the two never disagree.
        s += CoachLevelContext.promptSection() + "\n"

        // Per part: trend, personal best and what each lever is worth.
        let ledger = LevelLedger.shared
        let dayKey = LevelWiring.key(from: LevelDayFreeze.levelDay(now: now, calendar: calendar), calendar: calendar)
        if let frozen = ledger.entry(dayKey) ?? LevelDayFreeze.standIn(levelDay: dayKey, ledger: ledger) {
            let history = ledger.entries(from: "0000-01-01", through: frozen.day)
            let from7 = LevelWiring.shift(frozen.day, -6, calendar) ?? frozen.day
            let from30 = LevelWiring.shift(frozen.day, -29, calendar) ?? frozen.day
            let parts = await Task.detached(priority: .userInitiated) {
                CoachLevelUp.partLines(frozen: frozen, history: history, from7: from7, from30: from30)
            }.value
            s += parts
            let missing = frozen.missingInputs
            if missing.isEmpty {
                s += "Missing inputs: none.\n"
            } else {
                s += "Missing inputs (their weight is shared across the other parts): "
                s += missing.map { "\($0.label) (\($0.hint))" }.joined(separator: "; ") + "\n"
            }
        } else {
            s += "THE LEVEL IS NOT SCORED YET: no level has been written. Reason from the drivers below and say so.\n"
        }

        s += await drivers(repo: repo, todayKey: todayKey)

        // Today's Charge and the Effort band it recommends (the same rule as Today's hero ring).
        let noop = await repo.noopRecentDays(days: 3).first { $0.day == todayKey }
        let whoop = await repo.whoopRecentDays(days: 3).first { $0.day == todayKey }
        let metric = repo.days.last { $0.day == todayKey }
        let charge = whoop?.recovery ?? metric?.recovery ?? noop?.charge
        if let charge {
            s += String(format: "Today's Charge (%@): %.0f.", todayKey, charge)
            if let band = CoupledView.optimalStrainRange(recovery: charge) {
                let lo = StrainCalibration.effort100(strain21: Double(band.lowerBound))
                let hi = StrainCalibration.effort100(strain21: Double(band.upperBound))
                s += String(format: " Recommended Effort today: %.0f-%.0f of 100.", lo, hi)
            }
            if let effort = noop?.effort ?? metric?.strain {
                s += String(format: " Effort so far: %.0f.", effort)
            }
            s += "\n"
        } else {
            s += "Today's Charge (\(todayKey)): not measured yet.\n"
        }

        let plan = WeekPlanSource.shared.coachBlock(maxChars: 700)
        s += plan.isEmpty ? "Week plan: none running.\n" : "WEEK PLAN:\n" + plan + "\n"

        // Routines and time constraints, so the actions fit the day.
        s += (CoachRoutines.promptSection() ?? "Routines: none set.") + "\n"

        // Level goals only.
        let goalDay = Repository.localDayKey(now)
        let levelGoals = GoalStore.shared.activeGoals
            .filter { $0.metric.kind == .level || $0.metric.kind == .levelPart }
            .map { ProjectionSource.shared.assess($0, today: goalDay) }
        s += levelGoals.isEmpty ? "Level goals: none.\n" : GoalCoachSummary.block(levelGoals, asOf: goalDay) + "\n"
        return s
    }

    /// One line per part: score, weight, 7- and 30-day means, personal best, driver, and the app's
    /// estimate of the points it could add. Pure over the ledger rows.
    static func partLines(frozen: FrozenLevel, history: [FrozenLevel],
                          from7: String, from30: String) -> String {
        let breakdown = frozen.breakdown
        let multiplier = breakdown.stepPenalty
        var s = "PARTS IN DETAIL (score: 50 = own mean, 100 = own 95th percentile). Points are the APP ESTIMATE "
        s += "(engine headroom × effective weight × step multiplier ×\(String(format: "%.3f", multiplier))); quote them, never your own:\n"
        func score(_ entry: FrozenLevel, _ part: LevelPart) -> Double? {
            entry.parts.first { $0.part == part }?.score
        }
        func mean(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.reduce(0, +) / Double(xs.count) }
        func n(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "—" }
        for c in breakdown.components {
            let part = c.part
            var line = "- \(part.rawValue) (weight \(Int((part.weight * 100).rounded()))%"
            line += String(format: ", effective %.0f%%): ", c.effectiveWeight * 100)
            guard let now = c.score else {
                s += line + "not measured.\n"
                continue
            }
            let last7 = history.filter { $0.day >= from7 }.compactMap { score($0, part) }
            let last30 = history.filter { $0.day >= from30 }.compactMap { score($0, part) }
            line += "score \(n(now)) on \(frozen.day) · 7-day mean \(n(mean(last7))) · 30-day mean \(n(mean(last30)))"
            var best: (day: String, value: Double)? = nil
            for entry in history {
                if let v = score(entry, part), v > (best?.value ?? -.infinity) { best = (day: entry.day, value: v) }
            }
            if let best { line += " · personal best \(n(best.value)) (\(best.day))" }
            if let driver = frozen.drivers[part] { line += " · main driver \(driver.rawValue)" }
            let full = c.headroom * multiplier
            let perTen = 10 * c.effectiveWeight * multiplier
            line += String(format: " · app estimate: +%.1f Level points if this part reached its own 95th percentile; "
                           + "+%.1f per +10 part score (a realistic change over 2-4 weeks, the level being 7-day means)",
                           full, perTen)
            s += line + "\n"
        }
        return s
    }

    /// The raw figures behind the parts, last 7 days against the 30 before them where it means something.
    @MainActor
    private static func drivers(repo: Repository, todayKey: String) async -> String {
        let days = repo.days
        let last7 = Array(days.suffix(7))
        let last30 = Array(days.suffix(30))
        func mean(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.reduce(0, +) / Double(xs.count) }
        func f(_ v: Double?, _ format: String) -> String { v.map { String(format: format, $0) } ?? "—" }
        var s = "RECENT DRIVERS (7-day mean vs 30-day mean, newest day \(days.last?.day ?? "—")):\n"

        let sleep7 = mean(last7.compactMap { $0.totalSleepMin }).map { $0 / 60 }
        let need = AnalyticsEngine.Rest.engineNeedHours(day: todayKey)
        let debt = await repo.sleepDebtMinByDay()
        let debtLine = debt.keys.max().flatMap { day in debt[day].map { String(format: "%.1f h on %@", $0 / 60, day) } } ?? "—"
        s += "- Sleep: \(f(sleep7, "%.1f")) h asleep vs a need of \(f(need, "%.1f")) h; sleep debt \(debtLine).\n"
        s += "- HRV: \(f(mean(last7.compactMap { $0.avgHrv }), "%.0f")) ms vs \(f(mean(last30.compactMap { $0.avgHrv }), "%.0f")) ms. "
        s += "Resting HR: \(f(mean(last7.compactMap { $0.restingHr.map(Double.init) }), "%.0f")) bpm vs "
        s += "\(f(mean(last30.compactMap { $0.restingHr.map(Double.init) }), "%.0f")) bpm.\n"

        let workouts = await repo.workoutRows(days: 7)
        let minutes = workouts.compactMap { $0.durationS }.reduce(0, +) / 60
        let strength = workouts.filter { row in
            let n = row.sport.lowercased()
            return n.contains("strength") || n.contains("weight") || n.contains("lift") || n.contains("kraft")
        }
        s += String(format: "- Training, last 7 days: %ld sessions, %.0f min in total, %ld strength sessions.\n",
                    workouts.count, minutes, strength.count)

        let steps7 = mean(last7.compactMap { $0.steps.map(Double.init) })
        s += "- Steps: \(f(steps7, "%.0f"))/day vs the level's floor of \(LevelEngine.stepsFloor)/day.\n"

        let calm = await repo.bankedDaytimeRmssd()
        let calmDays = calm.keys.sorted()
        let calm7 = mean(calmDays.suffix(7).compactMap { calm[$0] })
        let calm30 = mean(calmDays.suffix(30).compactMap { calm[$0] })
        s += "- Daytime calm (still waking hours' RMSSD): \(f(calm7, "%.0f")) ms vs \(f(calm30, "%.0f")) ms.\n"
        s += "- Meditation: see the deduction in the level section above.\n"
        return s
    }
}

import Foundation

// StudyEngine.swift — the pure arithmetic behind Learn, the study timer in the Focus tab.
//
// Pure + deterministic: no clock, no store, no device calendar. The app hands in what it already
// has (sleep, Charge, Effort, the wearer's own check-ins, heart samples) and gets back phase plans,
// a daily guideline and plain counts, so every rule here is unit-testable without a strap.
//
// WHAT THIS DOES NOT CLAIM. Nothing here measures focus, cognitive load or fatigue. The study
// literature behind it is thin (fixed breaks help mood more than output; no study shows 25/5 is
// optimal; awake HRV is a weak, inconsistent signal of workload), so:
//   - the adaptive block length is led by the wearer's OWN feedback, not by HRV;
//   - live physiology only ever SUGGESTS a break, once per block, on conservative thresholds;
//   - the daily budget is a guideline from sleep, today's load and feedback, and it calibrates
//     slowly (20 % per day) toward what the wearer actually managed.
//
// Day keys are "yyyy-MM-dd" and are turned into whole day numbers by civil-day arithmetic, never
// through a time-zone-bearing calendar, so a key can never shift by a day on a travelling phone.

// MARK: - Modes and phases

/// How a study session is paced.
///
/// The block lengths are conventions, not findings: fixed breaks beat self-chosen ones on mood and
/// distraction in one trial, and Pomodoro did no better than free study in another. The modes are
/// offered as choices, never as "the optimal" one.
public enum StudyMode: String, Codable, CaseIterable, Sendable {
    /// 25 min work / 5 min break, a 15 min long break after every 4th work block.
    case classic
    /// 50 min work / 10 min break, a 20 min long break after every 2nd work block.
    case deep
    /// Work = the wearer's personal adaptive length (15...50 min), break = max(5, work / 5),
    /// a 15 min long break after every 4th work block.
    case adaptive
    /// Start/stop with no phases at all, for the wearer who wants a stopwatch.
    case free
}

/// The wearer's check-in after a session.
///
/// Self-report, because it is the only honest source here: the app cannot see concentration, and
/// subjective fatigue and performance often diverge, so the app asks rather than infers.
public struct StudyFeedback: Codable, Equatable, Sendable {
    /// "How mentally tired do you feel right now?" 0 (not at all) ... 100 (completely exhausted).
    public var fatigue: Int?
    /// "How well could you concentrate during this session?" 1 ... 7.
    public var focus: Int?
    /// Karolinska Sleepiness Scale 1 (extremely alert) ... 9 (very sleepy, fighting sleep). Evening sessions only.
    public var sleepiness: Int?

    /// Every field optional: a wearer who answers one question still gave evidence worth keeping.
    public init(fatigue: Int? = nil, focus: Int? = nil, sleepiness: Int? = nil) {
        self.fatigue = fatigue
        self.focus = focus
        self.sleepiness = sleepiness
    }
}

/// What a phase of a session is for.
public enum StudyPhaseKind: String, Codable, Sendable { case work, shortBreak, longBreak }

/// One phase of a planned session: what it is and how long it runs, in whole minutes.
public struct StudyPhase: Codable, Equatable, Sendable {
    public let kind: StudyPhaseKind
    public let minutes: Int

    /// A phase as planned; the runner turns it into a wall-clock end time when it starts.
    public init(kind: StudyPhaseKind, minutes: Int) {
        self.kind = kind
        self.minutes = minutes
    }
}

// MARK: - Timer

/// Phase plans and the adaptive block length.
public enum StudyTimer {
    /// Shortest adaptive work block. Below this a block is too short to settle into.
    public static let minWorkMinutes = 15
    /// Longest adaptive work block; the deliberate-practice literature rarely sees sessions much longer.
    public static let maxWorkMinutes = 50
    /// The adaptive length moves by this much per session at most, so one bad day cannot swing it.
    public static let adaptiveStepMinutes = 5
    /// Where the adaptive length starts before any feedback: the familiar Pomodoro block.
    public static let defaultAdaptiveWorkMinutes = 25
    /// Minutes before a work block ends that the pre-warning cue fires.
    public static let preWarningMinutes = 1

    /// A cap on planned blocks, so a wild input cannot build a huge array. The UI offers 1...8.
    private static let maxBlocks = 100

    /// The phase sequence for `blocks` work blocks (breaks between them; no trailing break after the last block).
    ///
    /// Free mode has no phases and returns an empty plan, as does `blocks <= 0`. In adaptive mode the
    /// work length is first clamped to 15...50 and rounded to the nearest 5, so a stale stored value
    /// can never produce an odd block.
    public static func phases(mode: StudyMode, adaptiveWorkMinutes: Int, blocks: Int) -> [StudyPhase] {
        guard blocks > 0 else { return [] }
        let work: Int
        let shortBreak: Int
        let longBreak: Int
        let longEvery: Int
        switch mode {
        case .classic:
            work = 25
            shortBreak = 5
            longBreak = 15
            longEvery = 4
        case .deep:
            work = 50
            shortBreak = 10
            longBreak = 20
            longEvery = 2
        case .adaptive:
            work = normalizedWorkMinutes(adaptiveWorkMinutes)
            shortBreak = max(5, Int((Double(work) / 5).rounded()))
            longBreak = 15
            longEvery = 4
        case .free:
            return []
        }
        let count = min(blocks, maxBlocks)
        var out: [StudyPhase] = []
        out.reserveCapacity(count * 2)
        for block in 1...count {
            out.append(StudyPhase(kind: .work, minutes: work))
            guard block < count else { break }
            if block % longEvery == 0 {
                out.append(StudyPhase(kind: .longBreak, minutes: longBreak))
            } else {
                out.append(StudyPhase(kind: .shortBreak, minutes: shortBreak))
            }
        }
        return out
    }

    /// The next adaptive work length from the last sessions' feedback (newest LAST). Feedback-led, at most one step per call:
    /// shorten by 5 when the newest feedback has fatigue >= 70, or when the two newest both have focus <= 3;
    /// lengthen by 5 when the newest has focus >= 5 and fatigue < 50 (or nil) AND `breaksExtendedOrSkipped` is true
    /// (the wearer kept working past the block end / skipped a break) — or when the three newest all have focus >= 6 and fatigue < 40.
    /// Otherwise unchanged. Always clamped to minWorkMinutes...maxWorkMinutes and a multiple of 5.
    ///
    /// Shortening is checked first: a tired wearer is the case worth getting right. The two rules can
    /// not both hold for the same newest check-in anyway. The three-session rule needs a fatigue
    /// answer on each (an unanswered fatigue is not evidence of being fresh); the behavioural rule
    /// accepts a missing one, because working past the bell is itself the evidence.
    public static func nextAdaptiveWorkMinutes(current: Int, recent: [StudyFeedback], breaksExtendedOrSkipped: Bool) -> Int {
        let base = normalizedWorkMinutes(current)
        guard let newest = recent.last else { return base }
        let n = recent.count

        var shorten = false
        if let fatigue = newest.fatigue, fatigue >= 70 { shorten = true }
        if n >= 2, isLowFocus(newest), isLowFocus(recent[n - 2]) { shorten = true }
        if shorten { return clampWork(base - adaptiveStepMinutes) }

        var lengthen = false
        if breaksExtendedOrSkipped, let focus = newest.focus, focus >= 5, (newest.fatigue ?? 0) < 50 {
            lengthen = true
        }
        if n >= 3, recent.suffix(3).allSatisfy({ isSteady($0) }) { lengthen = true }
        if lengthen { return clampWork(base + adaptiveStepMinutes) }

        return base
    }

    /// Focus answered and at most 3 of 7.
    private static func isLowFocus(_ feedback: StudyFeedback) -> Bool {
        guard let focus = feedback.focus else { return false }
        return focus <= 3
    }

    /// Focus at least 6 of 7 with fatigue answered and under 40.
    private static func isSteady(_ feedback: StudyFeedback) -> Bool {
        guard let focus = feedback.focus, let fatigue = feedback.fatigue else { return false }
        return focus >= 6 && fatigue < 40
    }

    /// Clamped into the adaptive range, then rounded to the nearest step. Clamping first keeps the
    /// arithmetic small for any input and the result inside 15...50 (both ends are multiples of 5).
    private static func normalizedWorkMinutes(_ minutes: Int) -> Int {
        let clamped = clampWork(minutes)
        let steps = (Double(clamped) / Double(adaptiveStepMinutes)).rounded()
        return clampWork(Int(steps) * adaptiveStepMinutes)
    }

    /// Bounded to minWorkMinutes...maxWorkMinutes.
    private static func clampWork(_ minutes: Int) -> Int {
        min(max(minutes, minWorkMinutes), maxWorkMinutes)
    }
}

// MARK: - Daily budget

/// What the app knows about today when it sizes the study guideline.
public struct StudyDayContext: Equatable, Sendable {
    public var sleepLastNightHours: Double?
    public var sleepMean7Hours: Double?
    /// Today's Charge 0...100.
    public var charge: Double?
    /// Today's Effort so far, 0...100 scale.
    public var effortToday: Double?
    /// Minutes already studied today.
    public var studiedTodayMinutes: Double

    /// Everything but the minutes studied is optional: a missing signal simply applies no factor.
    public init(sleepLastNightHours: Double? = nil, sleepMean7Hours: Double? = nil, charge: Double? = nil,
                effortToday: Double? = nil, studiedTodayMinutes: Double = 0) {
        self.sleepLastNightHours = sleepLastNightHours
        self.sleepMean7Hours = sleepMean7Hours
        self.charge = charge
        self.effortToday = effortToday
        self.studiedTodayMinutes = studiedTodayMinutes
    }
}

/// One reduction applied to today's guideline, worded for the screen.
public struct StudyBudgetFactor: Equatable, Sendable {
    public let label: String       // e.g. "Short night (5.4 h)"
    public let multiplier: Double  // e.g. 0.75

    /// A labelled multiplier, so the screen can say WHY the number is lower, not just that it is.
    public init(label: String, multiplier: Double) {
        self.label = label
        self.multiplier = multiplier
    }
}

/// Today's study guideline: a guideline from sleep, today's load and the wearer's feedback, never a limit.
public struct StudyBudget: Equatable, Sendable {
    public let capacityHours: Double       // the calibrated personal capacity
    public let factors: [StudyBudgetFactor] // only the ones that applied (multiplier != 1)
    public let totalHours: Double          // capacity x factors, clamped 0.5 ... 5
    public let remainingHours: Double      // max(0, total - studied today)
    public let calibrating: Bool           // still in the calibration phase

    /// The budget as computed by `StudyCapacity.budget`; public so previews and tests can build one.
    public init(capacityHours: Double, factors: [StudyBudgetFactor], totalHours: Double,
                remainingHours: Double, calibrating: Bool) {
        self.capacityHours = capacityHours
        self.factors = factors
        self.totalHours = totalHours
        self.remainingHours = remainingHours
        self.calibrating = calibrating
    }
}

/// The wearer's personal study capacity and the daily guideline built on it.
///
/// Capacity starts at 3 h (near the ~3.5 h/day of deliberate practice Ericsson observed — an
/// observation, not a limit) and moves 20 % of the way toward each day's evidence. Sleep is the
/// strongest of the factors because sleep loss is the best-evidenced hit to attention.
public enum StudyCapacity {
    public static let startHours = 3.0
    public static let minHours = 1.5
    public static let maxHours = 5.0
    public static let learningRate = 0.2
    /// Days with feedback needed before the calibration phase ends.
    public static let calibrationDays = 14

    /// The floor of the daily total. Unreachable from a clamped capacity, kept as a backstop.
    private static let minTotalHours = 0.5

    /// Factors: last night < 5 h x0.6, < 6 h x0.75 (only the stronger of the two); 7-day mean < 6.5 h x0.85;
    /// Charge < 34 x0.85; Effort today >= 70 x0.9. Total clamped 0.5...5 h. During calibration the total is NOT reduced
    /// below the capacity by more than the sleep factor (the wearer is meant to explore a little), and `calibrating` = true.
    ///
    /// "The sleep factor" is both sleep factors together (last night and the 7-day mean); during
    /// calibration the Charge and Effort factors are not applied and so are not listed, which keeps
    /// `factors` an exact account of `totalHours`. The capacity is clamped to 1.5...5 h first (a
    /// non-finite one falls back to the 3 h start). A sleep figure of 0 h or less is treated as no
    /// record rather than as a night without sleep.
    public static func budget(capacityHours: Double, context: StudyDayContext, daysWithFeedback: Int) -> StudyBudget {
        let capacity = clampCapacity(capacityHours.isFinite ? capacityHours : startHours)
        let calibrating = daysWithFeedback < calibrationDays
        var factors: [StudyBudgetFactor] = []

        if let night = context.sleepLastNightHours, night.isFinite, night > 0 {
            if night < 5 {
                factors.append(StudyBudgetFactor(label: "Short night (\(hoursText(night)) h)", multiplier: 0.6))
            } else if night < 6 {
                factors.append(StudyBudgetFactor(label: "Short night (\(hoursText(night)) h)", multiplier: 0.75))
            }
        }
        if let mean = context.sleepMean7Hours, mean.isFinite, mean > 0, mean < 6.5 {
            factors.append(StudyBudgetFactor(label: "Short sleep this week (\(hoursText(mean)) h average)",
                                             multiplier: 0.85))
        }
        if !calibrating {
            if let charge = context.charge, charge.isFinite, charge < 34 {
                factors.append(StudyBudgetFactor(label: "Low Charge (\(scoreText(charge)))", multiplier: 0.85))
            }
            if let effort = context.effortToday, effort.isFinite, effort >= 70 {
                factors.append(StudyBudgetFactor(label: "Hard day so far (Effort \(scoreText(effort)))",
                                                 multiplier: 0.9))
            }
        }

        var total = capacity
        for factor in factors { total *= factor.multiplier }
        total = min(max(total, minTotalHours), maxHours)

        let studiedMinutes = context.studiedTodayMinutes
        let studiedHours = studiedMinutes.isFinite ? max(0, studiedMinutes) / 60 : 0
        let remaining = max(0, total - studiedHours)

        return StudyBudget(capacityHours: capacity, factors: factors, totalHours: total,
                           remainingHours: remaining, calibrating: calibrating)
    }

    /// One day's evidence of capacity in hours, or nil when the day has no session with feedback.
    /// Hours studied in sessions whose feedback has fatigue < 60 AND focus >= 5 count fully; sessions with feedback
    /// otherwise count half; if the LAST session of the day (by order given, newest last) has fatigue >= 75, multiply the
    /// result by 0.8. Sessions without feedback are ignored.
    ///
    /// Counting fully needs BOTH answers: an unanswered question is not evidence of a good session.
    /// The end-of-day penalty reads the last session as given; when that one has no fatigue answer,
    /// nothing is known about how the day ended and no penalty applies.
    public static func dayEvidenceHours(sessions: [(minutes: Double, feedback: StudyFeedback?)]) -> Double? {
        var anyFeedback = false
        var hours = 0.0
        for session in sessions {
            guard let feedback = session.feedback else { continue }
            anyFeedback = true
            let minutes = (session.minutes.isFinite && session.minutes > 0) ? session.minutes : 0
            let weight = countsFully(feedback) ? 1.0 : 0.5
            hours += minutes / 60 * weight
        }
        guard anyFeedback else { return nil }
        if let last = sessions.last, let fatigue = last.feedback?.fatigue, fatigue >= 75 {
            hours *= 0.8
        }
        return hours
    }

    /// c + learningRate x (evidence - c), clamped minHours...maxHours.
    ///
    /// A non-finite capacity restarts from `startHours`; a non-finite evidence leaves the capacity
    /// unchanged (but clamped), so one corrupt day cannot poison the calibration.
    public static func updated(capacityHours c: Double, evidenceHours: Double) -> Double {
        let current = c.isFinite ? c : startHours
        guard evidenceHours.isFinite else { return clampCapacity(current) }
        return clampCapacity(current + learningRate * (evidenceHours - current))
    }

    /// Fatigue under 60 and focus at least 5, both answered.
    private static func countsFully(_ feedback: StudyFeedback) -> Bool {
        guard let fatigue = feedback.fatigue, let focus = feedback.focus else { return false }
        return fatigue < 60 && focus >= 5
    }

    /// Bounded to minHours...maxHours.
    private static func clampCapacity(_ hours: Double) -> Double {
        min(max(hours, minHours), maxHours)
    }

    /// Hours with one decimal, e.g. "5.4". `String(format:)` without a locale always uses a dot.
    private static func hoursText(_ hours: Double) -> String {
        String(format: "%.1f", hours)
    }

    /// A 0...100 score as a whole number, bounded first so a wild input cannot trap the conversion.
    private static func scoreText(_ score: Double) -> String {
        String(Int(min(max(score, 0), 100).rounded()))
    }
}

// MARK: - Physiology

/// One vitals sample taken during a session (the runner takes one every 30 s).
public struct StudyVitalSample: Codable, Equatable, Sendable {
    public let at: Date
    public let bpm: Int?
    /// RMSSD (ms) of the R-R intervals in the minute before `at`, nil when too few clean beats.
    public let rmssd: Double?

    /// Either reading may be missing; a sample with neither still marks that the runner was alive.
    public init(at: Date, bpm: Int?, rmssd: Double?) {
        self.at = at
        self.bpm = bpm
        self.rmssd = rmssd
    }
}

/// Why a break was suggested: which of the two conservative rules fired.
public enum StudyBreakSuggestion: String, Codable, Sendable { case heartRateHigh, rmssdLow }

/// Heart signals during a session, read relative to the wearer's own baseline.
///
/// Awake HRV is a weak and inconsistent marker of mental workload (long demanding tasks can even
/// raise it), and WHOOP-style RMSSD is validated in sleep, not at a desk. So these signals never
/// steer the timer; they only offer a break, at most once per block, after sustained evidence.
public enum StudyPhysiology {
    /// Plausible R-R range in ms, the same bounds as `HRVAnalyzer` (≈ 200 bpm ... 30 bpm).
    private static let rrMinMs: Double = 300
    private static let rrMaxMs: Double = 2000
    /// A beat more than this fraction away from the previous one is treated as an artefact.
    private static let maxBeatChange: Double = 0.20
    /// Fewer clean intervals than this and no RMSSD is reported.
    private static let minCleanIntervals = 20

    /// No suggestion before this much of the block has passed: settling in is not strain.
    private static let minBlockSeconds: TimeInterval = 15 * 60
    /// Width of each evidence window.
    private static let windowSeconds: TimeInterval = 5 * 60
    /// Heart rate must sit MORE than this far above resting for the whole recent window.
    private static let hrMarginBpm: Double = 15
    /// Samples with a bpm the recent window needs before the heart-rate rule may fire.
    private static let minHrSamples = 4
    /// Both windows' mean RMSSD must be BELOW this fraction of the baseline.
    private static let rmssdFraction: Double = 0.7
    /// Samples with an RMSSD each window needs before the RMSSD rule may fire.
    private static let minRmssdSamples = 3

    /// RMSSD of R-R intervals in ms after dropping implausible beats (< 300 or > 2000 ms) and beats differing from the
    /// previous by > 20 %; nil when fewer than 20 clean intervals remain.
    ///
    /// "The previous" is the beat just before in the input, when that one is plausible (a beat after
    /// an implausible one has nothing to be compared with and is kept). Successive differences are
    /// taken only between two clean beats that were neighbours in the input, so a dropped beat never
    /// produces a difference across the gap it left.
    public static func cleanRmssd(rrMs: [Double]) -> Double? {
        let n = rrMs.count
        guard n > 0 else { return nil }
        var clean = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let rr = rrMs[i]
            guard isPlausible(rr) else { continue }
            if i > 0 {
                let previous = rrMs[i - 1]
                if isPlausible(previous) && abs(rr - previous) > maxBeatChange * previous { continue }
            }
            clean[i] = true
        }
        let cleanCount = clean.filter { $0 }.count
        guard cleanCount >= minCleanIntervals else { return nil }

        var sumSquares = 0.0
        var differences = 0
        for i in 1..<n where clean[i] && clean[i - 1] {
            let d = rrMs[i] - rrMs[i - 1]
            sumSquares += d * d
            differences += 1
        }
        guard differences > 0 else { return nil }
        return (sumSquares / Double(differences)).squareRoot()
    }

    /// A conservative break SUGGESTION, never a command. Nil unless ALL hold: !alreadySuggestedThisBlock; at least 15 min
    /// since blockStart; and either (a) every sample with a bpm in the last 5 min (at least 4 such samples) is more than
    /// 15 bpm above restingHr, or (b) the mean RMSSD of the last 5 min AND of the 5 min before that are both below 70 %
    /// of baselineRmssd (each window needs at least 3 samples with rmssd). Nil inputs disable the matching rule.
    ///
    /// Windows: "the last 5 min" is [now − 5 min, now], "the 5 min before" is [now − 10 min, now − 5 min),
    /// so no sample counts twice. Samples after `now` are ignored. When both rules hold, heart rate is
    /// reported, being the plainer reading to show. A resting HR or baseline that is not a positive
    /// finite number disables its rule like nil does.
    public static func suggestion(samples: [StudyVitalSample], blockStart: Date, now: Date, restingHr: Double?,
                                  baselineRmssd: Double?, alreadySuggestedThisBlock: Bool) -> StudyBreakSuggestion? {
        guard !alreadySuggestedThisBlock else { return nil }
        guard now.timeIntervalSince(blockStart) >= minBlockSeconds else { return nil }
        let recentStart = now.addingTimeInterval(-windowSeconds)
        let olderStart = now.addingTimeInterval(-2 * windowSeconds)

        if let resting = restingHr, resting.isFinite, resting > 0 {
            var count = 0
            var allHigh = true
            for sample in samples where sample.at >= recentStart && sample.at <= now {
                guard let bpm = sample.bpm else { continue }
                count += 1
                if Double(bpm) <= resting + hrMarginBpm { allHigh = false }
            }
            if count >= minHrSamples && allHigh { return .heartRateHigh }
        }

        if let baseline = baselineRmssd, baseline.isFinite, baseline > 0 {
            let limit = baseline * rmssdFraction
            let recentMean = windowMeanRmssd(samples) { $0 >= recentStart && $0 <= now }
            let olderMean = windowMeanRmssd(samples) { $0 >= olderStart && $0 < recentStart }
            if let recentMean, let olderMean, recentMean < limit && olderMean < limit {
                return .rmssdLow
            }
        }
        return nil
    }

    /// Mean bpm and mean RMSSD over samples (nil when none).
    ///
    /// Each mean is over the samples that carry that reading; a missing reading is skipped, not zero.
    public static func summary(_ samples: [StudyVitalSample]) -> (meanBpm: Double?, meanRmssd: Double?) {
        var bpmSum = 0.0
        var bpmCount = 0
        var rmssdSum = 0.0
        var rmssdCount = 0
        for sample in samples {
            if let bpm = sample.bpm {
                bpmSum += Double(bpm)
                bpmCount += 1
            }
            if let rmssd = sample.rmssd, rmssd.isFinite {
                rmssdSum += rmssd
                rmssdCount += 1
            }
        }
        let meanBpm: Double? = bpmCount > 0 ? bpmSum / Double(bpmCount) : nil
        let meanRmssd: Double? = rmssdCount > 0 ? rmssdSum / Double(rmssdCount) : nil
        return (meanBpm: meanBpm, meanRmssd: meanRmssd)
    }

    /// Inside the plausible R-R range, ends included.
    private static func isPlausible(_ rr: Double) -> Bool {
        rr.isFinite && rr >= rrMinMs && rr <= rrMaxMs
    }

    /// Mean RMSSD of the samples whose time passes `contains`, or nil below `minRmssdSamples`.
    private static func windowMeanRmssd(_ samples: [StudyVitalSample], contains: (Date) -> Bool) -> Double? {
        var sum = 0.0
        var count = 0
        for sample in samples where contains(sample.at) {
            guard let rmssd = sample.rmssd, rmssd.isFinite else { continue }
            sum += rmssd
            count += 1
        }
        guard count >= minRmssdSamples else { return nil }
        return sum / Double(count)
    }
}

// MARK: - Stats

/// Weekly totals and streaks over the minutes studied per day.
///
/// Unlike the body streaks in `Streaks.swift`, a day missing from the map here is a day with no
/// study, so it breaks a run: the study log is complete by construction, it has no sync gaps.
public enum StudyStats {
    /// Minutes per ISO week (Monday start) for the `weeks` weeks ending with the week containing `today` (oldest first).
    /// `minutesByDay` keys are "yyyy-MM-dd".
    ///
    /// Each week is a whole Monday...Sunday. Keys that do not parse, and minutes that are not
    /// positive finite numbers, are ignored. An unparseable `today` yields `weeks` zeros.
    public static func weeklyMinutes(minutesByDay: [String: Double], today: String, weeks: Int) -> [Double] {
        guard weeks > 0 else { return [] }
        var out = [Double](repeating: 0, count: weeks)
        guard let todayNumber = StudyCivilDay.number(today) else { return out }
        let firstMonday = StudyCivilDay.mondayOnOrBefore(todayNumber) - 7 * (weeks - 1)
        for (key, minutes) in minutesByDay {
            guard minutes.isFinite, minutes > 0, let n = StudyCivilDay.number(key) else { continue }
            let offset = n - firstMonday
            guard offset >= 0 else { continue }
            let index = offset / 7
            guard index < weeks else { continue }
            out[index] += minutes
        }
        return out
    }

    /// Consecutive days ending today (or yesterday, if today has < threshold yet) with >= thresholdMinutes studied.
    ///
    /// Today not yet reaching the threshold is not a failure — the day is still open — so the run is
    /// counted from yesterday instead of reading zero all morning.
    public static func streakDays(minutesByDay: [String: Double], today: String, thresholdMinutes: Double = 25) -> Int {
        guard let todayNumber = StudyCivilDay.number(today) else { return 0 }
        let byNumber = minutesByNumber(minutesByDay)
        var day = meets(byNumber, todayNumber, thresholdMinutes) ? todayNumber : todayNumber - 1
        var streak = 0
        while meets(byNumber, day, thresholdMinutes) {
            streak += 1
            day -= 1
        }
        return streak
    }

    /// Longest such run anywhere in the history.
    public static func bestStreakDays(minutesByDay: [String: Double], thresholdMinutes: Double = 25) -> Int {
        let byNumber = minutesByNumber(minutesByDay)
        let qualifying: [Int] = byNumber.filter { $0.value >= thresholdMinutes }.keys.sorted()
        var best = 0
        var run = 0
        var previous: Int? = nil
        for n in qualifying {
            if let previous, n == previous + 1 {
                run += 1
            } else {
                run = 1
            }
            best = max(best, run)
            previous = n
        }
        return best
    }

    /// The map re-keyed by day number. Two spellings of one day (e.g. "2026-12-02" and "2026-12-2")
    /// are summed; non-finite or negative minutes are dropped.
    private static func minutesByNumber(_ minutesByDay: [String: Double]) -> [Int: Double] {
        var out: [Int: Double] = [:]
        for (key, minutes) in minutesByDay {
            guard minutes.isFinite, minutes >= 0, let n = StudyCivilDay.number(key) else { continue }
            out[n, default: 0] += minutes
        }
        return out
    }

    /// A day RECORDED with at least the threshold. An absent day never qualifies, which also keeps
    /// the streak walk finite whatever the threshold.
    private static func meets(_ byNumber: [Int: Double], _ day: Int, _ threshold: Double) -> Bool {
        guard let minutes = byNumber[day] else { return false }
        return minutes >= threshold
    }
}

// MARK: - Civil days

/// "yyyy-MM-dd" keys as whole day numbers, without a calendar or a time zone.
private enum StudyCivilDay {
    /// Days since 1970-01-01 (Howard Hinnant's days-from-civil), or nil for a key that does not parse.
    /// Years are bounded to 1...9999 so a wild key cannot overflow the arithmetic.
    static func number(_ key: String) -> Int? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, let y0 = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...9999).contains(y0), (1...12).contains(m), (1...31).contains(d) else { return nil }
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// The Monday of the ISO week containing day `n`. Day 0 (1970-01-01) was a Thursday.
    static func mondayOnOrBefore(_ n: Int) -> Int {
        let sinceMonday = ((n % 7) + 7 + 3) % 7
        return n - sinceMonday
    }
}

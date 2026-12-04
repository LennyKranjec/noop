import Foundation
import StrandAnalytics
import WhoopStore

// StudySessionLog.swift — every Learn session, stored, and the calibration that learns from them.
//
// THE SESSIONS live in `study-sessions.json` in the store directory (shape copied from `BreathSessionLog`):
// a versioned archive, decoded tolerantly — one record that no longer decodes is dropped, never the file —
// bounded to `maxSessions`, written `.atomic` off the main thread. The per-30-s vital samples are kept only
// for the newest `samplesKeptSessions` sessions; older ones keep their summary (mean HR, mean RMSSD).
//
// THE DAY'S MINUTES are banked as metricSeries `study_min` under the `noop-study` source, one row per local
// day. The day total is RE-DERIVED from the stored sessions on every write (never read-and-add), so a
// re-save can never double a day.
//
// THE CALIBRATION (`StudyCalibrationStore`) is a small UserDefaults JSON: the personal capacity in hours,
// the adaptive block length, how many days carried a check-in, and the last day folded into the capacity.
// It is recalibrated lazily — on opening Learn, starting a session or the morning brief — for every past
// day not yet folded in (`StudyCapacity.dayEvidenceHours` → `StudyCapacity.updated`).
//
// NOTHING HERE MEASURES FOCUS. The stored heart figures are context for the wearer; the capacity and the
// block length move only with the wearer's own check-ins.

/// One stored Learn session.
struct StudySessionRecord: Codable, Equatable, Identifiable {
    let id: UUID
    /// Local day the session started on ("yyyy-MM-dd").
    let day: String
    let mode: StudyMode
    let start: Date
    let end: Date
    /// The phases the session was planned with (empty for a free session).
    let plannedPhases: [StudyPhase]
    /// Minutes actually studied: the work phases that ran (cut short where skipped or ended), or for a free
    /// session the time between start and end minus the pauses.
    let workMinutes: Double
    /// The wearer kept working past a block's end (+5 min) or skipped a break.
    let breaksExtendedOrSkipped: Bool
    /// One sample per 30 s (bpm + the last minute's RMSSD). Emptied for older sessions; see the summary.
    var samples: [StudyVitalSample]
    let meanBpm: Double?
    let meanRmssd: Double?
    /// `LiveStressMonitor.current` (0–3) at the start and the end, nil when no recent reading.
    let stressStart: Double?
    let stressEnd: Double?
    /// How many break suggestions the session showed.
    let suggestionsShown: Int
    /// The check-in after the session, nil when skipped.
    var feedback: StudyFeedback?
    /// The subject or a short note, at most `StudySessionRecord.maxNoteLength` characters.
    var note: String?

    static let maxNoteLength = 200

    init(id: UUID, day: String, mode: StudyMode, start: Date, end: Date, plannedPhases: [StudyPhase],
         workMinutes: Double, breaksExtendedOrSkipped: Bool, samples: [StudyVitalSample],
         meanBpm: Double?, meanRmssd: Double?, stressStart: Double?, stressEnd: Double?,
         suggestionsShown: Int, feedback: StudyFeedback?, note: String?) {
        self.id = id
        self.day = day
        self.mode = mode
        self.start = start
        self.end = end
        self.plannedPhases = plannedPhases
        self.workMinutes = workMinutes
        self.breaksExtendedOrSkipped = breaksExtendedOrSkipped
        self.samples = samples
        self.meanBpm = meanBpm
        self.meanRmssd = meanRmssd
        self.stressStart = stressStart
        self.stressEnd = stressEnd
        self.suggestionsShown = suggestionsShown
        self.feedback = feedback
        self.note = note
    }

    enum CodingKeys: String, CodingKey {
        case id, day, mode, start, end, plannedPhases, workMinutes, breaksExtendedOrSkipped, samples
        case meanBpm, meanRmssd, stressStart, stressEnd, suggestionsShown, feedback, note
    }

    /// Tolerant: only the identity (id, day, start) is required; every other field falls back to a neutral
    /// value, so a later version's record (or a renamed mode) still reads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        day = try c.decode(String.self, forKey: .day)
        start = try c.decode(Date.self, forKey: .start)
        end = (try? c.decode(Date.self, forKey: .end)) ?? start
        mode = (try? c.decode(StudyMode.self, forKey: .mode)) ?? .free
        plannedPhases = (try? c.decode([StudyPhase].self, forKey: .plannedPhases)) ?? []
        workMinutes = (try? c.decode(Double.self, forKey: .workMinutes)) ?? 0
        breaksExtendedOrSkipped = (try? c.decode(Bool.self, forKey: .breaksExtendedOrSkipped)) ?? false
        samples = (try? c.decode([StudyVitalSample].self, forKey: .samples)) ?? []
        meanBpm = try? c.decodeIfPresent(Double.self, forKey: .meanBpm)
        meanRmssd = try? c.decodeIfPresent(Double.self, forKey: .meanRmssd)
        stressStart = try? c.decodeIfPresent(Double.self, forKey: .stressStart)
        stressEnd = try? c.decodeIfPresent(Double.self, forKey: .stressEnd)
        suggestionsShown = (try? c.decode(Int.self, forKey: .suggestionsShown)) ?? 0
        feedback = try? c.decodeIfPresent(StudyFeedback.self, forKey: .feedback)
        note = try? c.decodeIfPresent(String.self, forKey: .note)
    }
}

/// One archived record, or nil when it no longer decodes (so one bad record never loses the file).
private struct LossyStudySessionRecord: Decodable {
    let record: StudySessionRecord?

    init(from decoder: Decoder) throws {
        record = try? StudySessionRecord(from: decoder)
    }
}

/// The file's shape: a version and the sessions, oldest first.
struct StudySessionArchive: Codable {
    static let currentVersion = 1

    var version: Int
    var sessions: [StudySessionRecord]

    init(sessions: [StudySessionRecord]) {
        self.version = Self.currentVersion
        self.sessions = sessions
    }

    enum CodingKeys: String, CodingKey {
        case version, sessions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? Self.currentVersion
        let lossy: [LossyStudySessionRecord] = (try? c.decode([LossyStudySessionRecord].self, forKey: .sessions)) ?? []
        sessions = lossy.compactMap { $0.record }
    }
}

/// The stored Learn sessions (see the file header).
@MainActor
final class StudySessionLog: ObservableObject {

    static let shared = StudySessionLog()

    static let fileName = "study-sessions.json"
    static let key = "study_min"
    static let source = "noop-study"
    /// Bounded: years of daily sessions.
    static let maxSessions = 2000
    /// Sessions (newest) that keep their per-30-s samples; older ones keep the summary only.
    static let samplesKeptSessions = 60

    @Published private(set) var sessions: [StudySessionRecord]
    /// Bumped on every write, so a screen can rebuild its figures from one de-duplicated signal.
    @Published private(set) var revision = 0

    private let fileURL: URL?
    private static let ioQueue = DispatchQueue(label: "telos.study.sessions.io", qos: .utility)

    init(fileURL: URL? = StudySessionLog.defaultFileURL()) {
        self.fileURL = fileURL
        self.sessions = Self.load(fileURL)
    }

    nonisolated static func defaultFileURL() -> URL? {
        guard let path = try? StorePaths.defaultDatabasePath() else { return nil }
        return URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(fileName)
    }

    nonisolated static func load(_ url: URL?) -> [StudySessionRecord] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let archive = try? decoder.decode(StudySessionArchive.self, from: data) else { return [] }
        return archive.sessions.sorted { $0.start < $1.start }
    }

    private func save() {
        guard let fileURL else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(StudySessionArchive(sessions: sessions)) else { return }
        // A serial queue: two quick saves land in order, and the main thread never waits on the disk.
        Self.ioQueue.async {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: - Pure helpers

    /// Minutes studied on `day`, from the stored sessions.
    nonisolated static func dayMinutes(_ sessions: [StudySessionRecord], day: String) -> Double {
        sessions.filter { $0.day == day }.reduce(0) { $0 + $1.workMinutes }
    }

    /// Minutes studied per local day ("yyyy-MM-dd").
    nonisolated static func minutesByDay(_ sessions: [StudySessionRecord]) -> [String: Double] {
        var out: [String: Double] = [:]
        for s in sessions { out[s.day, default: 0] += s.workMinutes }
        return out
    }

    /// The bounds: at most `maxSessions`, and samples only on the newest `samplesKeptSessions`.
    nonisolated static func trimmed(_ sessions: [StudySessionRecord]) -> [StudySessionRecord] {
        var out = sessions
        if out.count > maxSessions { out.removeFirst(out.count - maxSessions) }
        let keepFrom = max(0, out.count - samplesKeptSessions)
        for i in 0..<keepFrom where !out[i].samples.isEmpty {
            out[i].samples = []
        }
        return out
    }

    // MARK: - Writing

    /// Store a finished session (before its check-in) and re-bank its day's minutes.
    func append(_ record: StudySessionRecord, repo: Repository?) async {
        var list = sessions
        list.removeAll { $0.id == record.id }
        list.append(record)
        list.sort { $0.start < $1.start }
        sessions = Self.trimmed(list)
        revision += 1
        save()
        await bankDay(record.day, repo: repo)
    }

    /// Attach the check-in (and the note) to a stored session.
    func updateFeedback(id: UUID, feedback: StudyFeedback?, note: String?, repo: Repository?) async {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        var record = sessions[index]
        record.feedback = feedback
        record.note = note
        sessions[index] = record
        revision += 1
        save()
        await bankDay(record.day, repo: repo)
    }

    private func bankDay(_ day: String, repo: Repository?) async {
        guard let repo else { return }
        await repo.upsertStudyMinutes(day: day, minutes: Self.dayMinutes(sessions, day: day))
    }
}

// MARK: - Calibration

/// The personal study capacity and the adaptive block length, learned from the wearer's check-ins.
@MainActor
final class StudyCalibrationStore: ObservableObject {

    /// The stored state (UserDefaults JSON).
    struct State: Codable, Equatable {
        var capacityHours: Double
        var adaptiveWorkMinutes: Int
        /// Distinct days with at least one check-in (ends the calibration phase at
        /// `StudyCapacity.calibrationDays`).
        var daysWithFeedback: Int
        /// The last past day already folded into `capacityHours`.
        var lastCalibratedDay: String?
        /// The last day counted in `daysWithFeedback`.
        var lastFeedbackDay: String?

        static let initial = State(capacityHours: StudyCapacity.startHours,
                                   adaptiveWorkMinutes: StudyTimer.defaultAdaptiveWorkMinutes,
                                   daysWithFeedback: 0, lastCalibratedDay: nil, lastFeedbackDay: nil)

        init(capacityHours: Double, adaptiveWorkMinutes: Int, daysWithFeedback: Int,
             lastCalibratedDay: String?, lastFeedbackDay: String?) {
            self.capacityHours = capacityHours
            self.adaptiveWorkMinutes = adaptiveWorkMinutes
            self.daysWithFeedback = daysWithFeedback
            self.lastCalibratedDay = lastCalibratedDay
            self.lastFeedbackDay = lastFeedbackDay
        }

        enum CodingKeys: String, CodingKey {
            case capacityHours, adaptiveWorkMinutes, daysWithFeedback, lastCalibratedDay, lastFeedbackDay
        }

        /// Tolerant: a missing or unreadable field takes the starting value.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            capacityHours = (try? c.decode(Double.self, forKey: .capacityHours)) ?? StudyCapacity.startHours
            adaptiveWorkMinutes = (try? c.decode(Int.self, forKey: .adaptiveWorkMinutes))
                ?? StudyTimer.defaultAdaptiveWorkMinutes
            daysWithFeedback = (try? c.decode(Int.self, forKey: .daysWithFeedback)) ?? 0
            lastCalibratedDay = try? c.decodeIfPresent(String.self, forKey: .lastCalibratedDay)
            lastFeedbackDay = try? c.decodeIfPresent(String.self, forKey: .lastFeedbackDay)
        }
    }

    static let shared = StudyCalibrationStore()
    static let defaultsKey = "study.calibration.v1"

    @Published private(set) var state: State
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(State.self, from: data) {
            self.state = decoded
        } else {
            self.state = State.initial
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Today's guideline from the calibrated capacity and `context`, capped by the end of the workday.
    func budget(context: StudyDayContext, now: Date = Date()) -> StudyBudget {
        let budget = StudyCapacity.budget(capacityHours: state.capacityHours, context: context,
                                          daysWithFeedback: state.daysWithFeedback)
        return Self.cappedByWorkEnd(budget, workEnd: CoachRoutines.read().workEnd, now: now)
    }

    /// NO STUDY AFTER THE WORKDAY ENDS (owner, 2026-12: from the routine's work end on, the evening is for
    /// reading only). What is left today is never more than the time to that end, and none after it. The
    /// end comes from Routines (More → Routines → work ends), the same constraint the coach plans around.
    /// An end before 04:00 is read as no end, not as a workday that is always over.
    static func cappedByWorkEnd(_ budget: StudyBudget, workEnd: Int?, now: Date,
                                calendar: Calendar = .current) -> StudyBudget {
        guard let workEnd, workEnd >= 4 * 60 else { return budget }
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minuteOfDay: Int = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        let left: Double = Double(max(0, workEnd - minuteOfDay)) / 60
        guard left < budget.remainingHours else { return budget }
        let clock: String = CoachRoutines.clock(workEnd)
        let label: String = left <= 0 ? "Workday over at " + clock : "Workday ends at " + clock
        let factor = StudyBudgetFactor(label: label, multiplier: 1)
        return StudyBudget(capacityHours: budget.capacityHours, factors: budget.factors + [factor],
                           totalHours: budget.totalHours, remainingHours: left, calibrating: budget.calibrating)
    }

    /// Fold every PAST day not yet calibrated into the capacity (oldest first). Today is never folded in:
    /// its sessions are still coming.
    func recalibrate(sessions: [StudySessionRecord], today: String) {
        let pending: [String] = Self.pendingDays(sessions, after: state.lastCalibratedDay, before: today)
        guard let last = pending.last else { return }
        var capacity = state.capacityHours
        for day in pending {
            let ordered = sessions.filter { $0.day == day }.sorted { $0.start < $1.start }
            let input: [(minutes: Double, feedback: StudyFeedback?)] = ordered.map { s in
                (minutes: s.workMinutes, feedback: s.feedback)
            }
            if let evidence = StudyCapacity.dayEvidenceHours(sessions: input) {
                capacity = StudyCapacity.updated(capacityHours: capacity, evidenceHours: evidence)
            }
        }
        var next = state
        next.capacityHours = capacity
        next.lastCalibratedDay = last
        state = next
        save()
    }

    /// The days with sessions strictly after `after` and strictly before `before`, ascending. Pure.
    nonisolated static func pendingDays(_ sessions: [StudySessionRecord], after: String?,
                                        before: String) -> [String] {
        var days = Set<String>()
        for s in sessions where s.day < before {
            if let after, s.day <= after { continue }
            days.insert(s.day)
        }
        return days.sorted()
    }

    /// A check-in was saved for a session on `day`: count the day once.
    func noteFeedback(day: String) {
        guard state.lastFeedbackDay != day else { return }
        var next = state
        next.daysWithFeedback += 1
        next.lastFeedbackDay = day
        state = next
        save()
    }

    /// After an adaptive session's check-in: the next block length from the newest adaptive check-ins
    /// (newest last) and whether this session ran past a block or skipped a break.
    func updateAdaptive(sessions: [StudySessionRecord], latest: StudySessionRecord) {
        let feedback: [StudyFeedback] = sessions.filter { $0.mode == .adaptive }.compactMap { $0.feedback }
        let recent: [StudyFeedback] = Array(feedback.suffix(3))
        let next = StudyTimer.nextAdaptiveWorkMinutes(current: state.adaptiveWorkMinutes, recent: recent,
                                                      breaksExtendedOrSkipped: latest.breaksExtendedOrSkipped)
        guard next != state.adaptiveWorkMinutes else { return }
        var updated = state
        updated.adaptiveWorkMinutes = next
        state = updated
        save()
    }
}

// MARK: - Today's context

/// Today's inputs to the study guideline, read from the repository. Cached for ten minutes, so the Focus
/// tab's tile and the Learn screen share one read.
@MainActor
enum LearnDayContextLoader {
    private static var cached: (day: String, at: Date, context: StudyDayContext)?
    static let freshSeconds: TimeInterval = 600

    /// Today's sleep, Charge and Effort. `studiedTodayMinutes` is left at 0 — the caller adds it from the log.
    static func context(repo: Repository, now: Date = Date()) async -> StudyDayContext {
        let key = Repository.localDayKey(now)
        if let hit = cached, hit.day == key, now.timeIntervalSince(hit.at) < freshSeconds {
            return hit.context
        }
        let row: DailyMetric? = repo.days.first { $0.day == key }
        let own = await repo.noopScores(day: key)
        let cloudCharge: Double? = await repo.whoopCloudDay(key)?.recovery
        // WHOOP's own night first, as the morning brief reads it.
        let charge: Double? = cloudCharge ?? own.charge ?? row?.recovery
        let effortNow: TodayEffortNow = await repo.todayEffortNow(now: now)
        let fromKey = Repository.localDayKey(now.addingTimeInterval(-6 * 86_400))
        let sleep = sleepFigures(days: repo.days, today: repo.today, fromKey: fromKey, toKey: key)
        let context = StudyDayContext(sleepLastNightHours: sleep.last, sleepMean7Hours: sleep.mean7,
                                      charge: charge, effortToday: effortNow.effort100,
                                      studiedTodayMinutes: 0)
        cached = (day: key, at: now, context: context)
        return context
    }

    /// Last night's sleep (hours, from today's row) and the mean of the days `fromKey...toKey` (at least
    /// three nights, else nil). Pure.
    nonisolated static func sleepFigures(days: [DailyMetric], today: DailyMetric?, fromKey: String,
                                         toKey: String) -> (last: Double?, mean7: Double?) {
        var last: Double?
        if let minutes = today?.totalSleepMin, minutes > 0 { last = minutes / 60 }
        let nights: [Double] = days
            .filter { $0.day >= fromKey && $0.day <= toKey }
            .compactMap { $0.totalSleepMin }
            .filter { $0 > 0 }
        let mean: Double? = nights.count >= 3 ? nights.reduce(0, +) / Double(nights.count) / 60 : nil
        return (last: last, mean7: mean)
    }
}

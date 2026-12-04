import SwiftUI
import Combine
import StrandAnalytics
import StrandDesign
#if canImport(UserNotifications)
import UserNotifications
#endif

// StudySessionView.swift — the study timer while it runs: full screen, dark, calm.
//
// TIME COMES FROM THE CLOCK, never from counted ticks. Every phase has a wall-clock end; the phases are
// chained (the next starts where the last ended), so a locked phone or a suspended app is caught up the
// moment it returns, and a session that finished in the pocket ends at its last phase's end, not later.
//
// ONLY THE COUNTDOWN TICKS. The runner publishes on a phase change, a pause or a suggestion — a handful
// of times per block. The per-second figure is one small leaf (`LearnClockText`) that redraws itself; the
// live heart rate is another leaf with its own de-duplicated subscription. The screen around them does not
// re-render every second.
//
// CUES (research: rhythm is what makes vibrations tell apart): work → break 2 short pulses, break → work 3,
// long break 1 long, one minute before a block ends 1 short, a break suggestion 2 long. Each plays the phone
// haptic too. Strap pulses are separate `buzz(loops: 1)` calls 900 ms apart (one loop ≈ 670 ms of motor).
// In the background a local notification for every upcoming phase end is the backup; it is cancelled the
// moment the app is back, so the cue is never doubled on screen.
//
// THE HEART IS CONTEXT, NOT A VERDICT. Every 30 s a sample (bpm + the last minute's RMSSD) is kept; the
// engine (`StudyPhysiology.suggestion`) may SUGGEST a break at most once a block — never a command, and
// nothing on screen claims to measure focus or fatigue.

/// What the big figure shows.
enum LearnClockFace: Equatable {
    /// Counting down to a phase end.
    case countdown(until: Date)
    /// Counting up (a free session): `base` seconds already banked, plus the time since `since`.
    case countUp(base: TimeInterval, since: Date)
    /// Paused at this many seconds.
    case frozen(seconds: TimeInterval)
}

// MARK: - The runner

/// The session's timing, cues, samples and record. Publishes only on phase changes, pauses and suggestions.
@MainActor
final class LearnSessionRunner: ObservableObject {
    let plan: LearnPlan

    @Published private(set) var phaseIndex = 0
    @Published private(set) var clock: LearnClockFace = .frozen(seconds: 0)
    @Published private(set) var paused = false
    @Published private(set) var suggestion: StudyBreakSuggestion?
    /// The finished session, once it is stored (drives the check-in).
    @Published private(set) var record: StudySessionRecord?
    /// The session ended too short to keep (under a minute studied): the screen just closes.
    @Published private(set) var discarded = false

    private(set) var ended = false
    private var started = false
    private weak var model: AppModel?
    private var startedAt = Date()
    private var phaseStart = Date()
    private var phaseEnd = Date()
    private var phaseLength: TimeInterval = 0
    private var pausedRemaining: TimeInterval = 0
    private var freeBanked: TimeInterval = 0
    private var freeResumedAt = Date()
    private var freeBlockStart = Date()
    private var workSeconds: TimeInterval = 0
    private var preWarned = false
    private var suggestedThisBlock = false
    private var breaksExtendedOrSkipped = false
    private var samples: [StudyVitalSample] = []
    private var lastSampleAt = Date()
    private var suggestionsShown = 0
    private var stressStart: Double?
    private var restingHr: Double?
    private var baselineRmssd: Double?
    private var inBackground = false
    private var ticker: AnyCancellable?
    private var pendingCues: [DispatchWorkItem] = []

    /// Seconds between vital samples (and break-suggestion checks).
    static let sampleSeconds: TimeInterval = 30
    /// The most phase-end notifications kept pending (iOS allows 64 per app).
    static let maxNotifications = 40
    static let notificationIds: [String] = (0..<maxNotifications).map { "telos.study.phase.\($0)" }

    init(plan: LearnPlan) {
        self.plan = plan
    }

    var phases: [StudyPhase] { plan.phases }
    /// A free session, or a plan that came without phases.
    var isFree: Bool { plan.phases.isEmpty }

    var currentKind: StudyPhaseKind {
        guard !isFree else { return .work }
        return phases[min(max(phaseIndex, 0), phases.count - 1)].kind
    }

    // MARK: Words for the screen

    /// FOCUS / BREAK / LONG BREAK / FREE.
    var phaseWord: String {
        if isFree { return "FREE" }
        return Self.word(currentKind).uppercased()
    }

    /// "Block 2 of 4" (during a break: the block just done).
    var blockLine: String {
        if isFree { return "Start and stop as you like" }
        let total = phases.filter { $0.kind == .work }.count
        let done = phases.prefix(phaseIndex + 1).filter { $0.kind == .work }.count
        return "Block \(max(done, 1)) of \(total)"
    }

    /// What comes next.
    var nextLine: String {
        if isFree { return "" }
        let next = phaseIndex + 1
        guard next < phases.count else { return "Then: a short check-in" }
        let phase = phases[next]
        return "Next: \(Self.word(phase.kind)) \u{00B7} \(phase.minutes) min"
    }

    static func word(_ kind: StudyPhaseKind) -> String {
        switch kind {
        case .work: return "Focus"
        case .shortBreak: return "Break"
        case .longBreak: return "Long break"
        }
    }

    // MARK: Start / stop

    /// Start the clock (once).
    func start(model: AppModel) {
        guard !started else { return }
        started = true
        self.model = model
        let now = Date()
        startedAt = now
        lastSampleAt = now
        stressStart = LiveStressMonitor.shared.current
        if isFree {
            freeResumedAt = now
            freeBlockStart = now
            clock = .countUp(base: 0, since: now)
        } else {
            enter(phase: 0, at: now)
        }
        ticker = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] date in self?.tick(date) }
        let repo = model.repo
        let rest = model.profile.zoneRestingHR
        let sleepRest: Double? = rest.source == .fallback ? nil : rest.bpm
        Task { [weak self] in
            await self?.loadBaselines(repo: repo, sleepRestingHR: sleepRest)
        }
    }

    /// The personal references the suggestion compares against: today's waking resting HR and the median of
    /// the last 14 banked daytime RMSSD values. Either may stay nil, which disables its rule.
    private func loadBaselines(repo: Repository, sleepRestingHR: Double?) async {
        restingHr = await repo.wakingRestingHR(day: Repository.localDayKey(Date()), sleepRestingHR: sleepRestingHR)
        let banked: [String: Double] = await repo.bankedDaytimeRmssd()
        let recent: [Double] = banked.keys.sorted().suffix(14).compactMap { banked[$0] }
        baselineRmssd = Self.median(recent)
    }

    nonisolated static func median(_ values: [Double]) -> Double? {
        let xs = values.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !xs.isEmpty else { return nil }
        let mid = xs.count / 2
        return xs.count % 2 == 1 ? xs[mid] : (xs[mid - 1] + xs[mid]) / 2
    }

    /// The screen went away: a session still running is ended and kept.
    func tearDown() {
        if started && !ended { end() }
        ticker?.cancel()
        ticker = nil
        pendingCues.forEach { $0.cancel() }
        pendingCues.removeAll()
        cancelNotifications()
    }

    // MARK: The clock

    private func enter(phase index: Int, at start: Date) {
        guard index < phases.count else {
            finish(at: start)
            return
        }
        phaseIndex = index
        phaseStart = start
        phaseLength = TimeInterval(phases[index].minutes * 60)
        phaseEnd = start.addingTimeInterval(phaseLength)
        preWarned = false
        suggestedThisBlock = false
        suggestion = nil
        clock = .countdown(until: phaseEnd)
    }

    private func tick(_ now: Date) {
        guard started, !ended, !paused else { return }
        if !isFree {
            var lastBoundary: Date?
            // Catch up every phase that ended meanwhile (a suspended app comes back here).
            while !ended && now >= phaseEnd {
                let boundary = phaseEnd
                if currentKind == .work { workSeconds += phaseLength }
                lastBoundary = boundary
                enter(phase: phaseIndex + 1, at: boundary)
            }
            // Only a change that happened just now is cued; one long past was the notification's.
            if let boundary = lastBoundary, now.timeIntervalSince(boundary) < 5 { cueCurrent() }
            if ended { return }
            preWarnIfDue(now)
        }
        sampleIfDue(now)
    }

    private func remaining(_ now: Date) -> TimeInterval {
        paused ? pausedRemaining : max(0, phaseEnd.timeIntervalSince(now))
    }

    private func elapsedInPhase(_ now: Date) -> TimeInterval {
        max(0, phaseLength - remaining(now))
    }

    private func freeElapsed(_ now: Date) -> TimeInterval {
        paused ? freeBanked : freeBanked + max(0, now.timeIntervalSince(freeResumedAt))
    }

    // MARK: Controls

    /// Pause or resume. A paused phase keeps its remaining time; a paused free session its elapsed time.
    func togglePause() {
        guard started, !ended else { return }
        let now = Date()
        if paused {
            paused = false
            lastSampleAt = now
            if isFree {
                freeResumedAt = now
                clock = .countUp(base: freeBanked, since: now)
            } else {
                phaseEnd = now.addingTimeInterval(pausedRemaining)
                clock = .countdown(until: phaseEnd)
            }
        } else {
            if isFree {
                freeBanked += max(0, now.timeIntervalSince(freeResumedAt))
                clock = .frozen(seconds: freeBanked)
            } else {
                pausedRemaining = max(0, phaseEnd.timeIntervalSince(now))
                clock = .frozen(seconds: pausedRemaining)
            }
            paused = true
        }
        TelosHaptics.play(.select)
    }

    /// Skip to the next phase. Skipping a break counts as working on through it.
    func skip() {
        guard started, !ended, !isFree else { return }
        let now = Date()
        if currentKind == .work {
            workSeconds += elapsedInPhase(now)
        } else {
            breaksExtendedOrSkipped = true
        }
        paused = false
        enter(phase: phaseIndex + 1, at: now)
        cueCurrent()
    }

    /// Five more minutes on this work block (the wearer kept going — the adaptive length notes it).
    func extendWork() {
        guard started, !ended, !isFree, currentKind == .work else { return }
        let extra = TimeInterval(StudyTimer.adaptiveStepMinutes * 60)
        phaseLength += extra
        breaksExtendedOrSkipped = true
        preWarned = false
        if paused {
            pausedRemaining += extra
            clock = .frozen(seconds: pausedRemaining)
        } else {
            phaseEnd = phaseEnd.addingTimeInterval(extra)
            clock = .countdown(until: phaseEnd)
        }
        TelosHaptics.play(.select)
    }

    /// The suggestion's "Take a break": a free session pauses, a work block skips to its break.
    func takeBreak() {
        suggestion = nil
        if isFree {
            if !paused { togglePause() }
        } else if currentKind == .work {
            skip()
        }
    }

    func dismissSuggestion() {
        suggestion = nil
    }

    /// End now. What ran of the current work block counts.
    func end() {
        guard started, !ended else { return }
        let now = Date()
        if isFree {
            workSeconds = freeElapsed(now)
        } else if currentKind == .work {
            workSeconds += elapsedInPhase(now)
        }
        finish(at: now)
    }

    private func finish(at end: Date) {
        guard !ended else { return }
        ended = true
        ticker?.cancel()
        ticker = nil
        cancelNotifications()
        ScreenIdle.keepAwake(false)
        suggestion = nil
        let minutes = workSeconds / 60
        guard minutes >= 1 else {
            discarded = true
            return
        }
        let summary = StudyPhysiology.summary(samples)
        let rec = StudySessionRecord(id: UUID(),
                                     day: Repository.localDayKey(startedAt),
                                     mode: plan.mode,
                                     start: startedAt,
                                     end: end,
                                     plannedPhases: phases,
                                     workMinutes: minutes,
                                     breaksExtendedOrSkipped: breaksExtendedOrSkipped,
                                     samples: samples,
                                     meanBpm: summary.meanBpm,
                                     meanRmssd: summary.meanRmssd,
                                     stressStart: stressStart,
                                     stressEnd: LiveStressMonitor.shared.current,
                                     suggestionsShown: suggestionsShown,
                                     feedback: nil,
                                     note: plan.note)
        record = rec
        let repo = model?.repo
        Task { await StudySessionLog.shared.append(rec, repo: repo) }
    }

    // MARK: Vitals and the break suggestion

    private func sampleIfDue(_ now: Date) {
        guard now.timeIntervalSince(lastSampleAt) >= Self.sampleSeconds else { return }
        lastSampleAt = now
        let bpm: Int? = model?.bpm
        var rmssd: Double?
        // R-R only while a heart rate is live: a stale buffer must not read as this minute.
        if bpm != nil, let rr = model?.live.rrRecent {
            rmssd = StudyPhysiology.cleanRmssd(rrMs: rr.map { Double($0) })
        }
        samples.append(StudyVitalSample(at: now, bpm: bpm, rmssd: rmssd))
        checkSuggestion(now)
    }

    private func checkSuggestion(_ now: Date) {
        guard suggestion == nil, currentKind == .work else { return }
        let blockStart: Date = isFree ? freeBlockStart : phaseStart
        let found = StudyPhysiology.suggestion(samples: samples, blockStart: blockStart, now: now,
                                               restingHr: restingHr, baselineRmssd: baselineRmssd,
                                               alreadySuggestedThisBlock: suggestedThisBlock)
        guard let found else { return }
        suggestion = found
        suggestionsShown += 1
        // A free session has no blocks: the next suggestion waits another full window from now.
        if isFree { freeBlockStart = now } else { suggestedThisBlock = true }
        pulses(2, loops: 2, gapMs: 2000)
        TelosHaptics.play(.warning)
    }

    // MARK: Cues

    private func preWarnIfDue(_ now: Date) {
        guard !preWarned, currentKind == .work, phaseLength > 120 else { return }
        let lead = TimeInterval(StudyTimer.preWarningMinutes * 60)
        guard remaining(now) <= lead else { return }
        preWarned = true
        pulses(1, loops: 1, gapMs: 0)
        TelosHaptics.play(.tick)
    }

    /// The cue for the phase just entered (or for the end of the session).
    private func cueCurrent() {
        if ended {
            pulses(2, loops: 1, gapMs: 900)
            TelosHaptics.play(.success)
            return
        }
        switch currentKind {
        case .work:
            pulses(3, loops: 1, gapMs: 900)
            TelosHaptics.play(.summon)
        case .shortBreak:
            pulses(2, loops: 1, gapMs: 900)
            TelosHaptics.play(.success)
        case .longBreak:
            pulses(1, loops: 3, gapMs: 0)
            TelosHaptics.play(.success)
        }
    }

    /// `count` strap pulses of `loops` each, `gapMs` apart. Silent without an encrypted bond (the command
    /// characteristic is gated on it).
    private func pulses(_ count: Int, loops: UInt8, gapMs: Int) {
        guard let model, model.live.bonded, model.live.encryptedBond, count > 0 else { return }
        pendingCues.removeAll { $0.isCancelled }
        if pendingCues.count > 12 { pendingCues.removeFirst(pendingCues.count - 12) }
        for i in 0..<count {
            let item = DispatchWorkItem { [weak self] in self?.buzzNow(loops: loops) }
            pendingCues.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(gapMs * i), execute: item)
        }
    }

    private func buzzNow(loops: UInt8) {
        model?.buzz(loops: loops)
    }

    // MARK: Background

    /// The app moved to / from the background (the view forwards `scenePhase`). The notifications are the
    /// backup for a suspended app only.
    func sceneDidChange(background: Bool) {
        inBackground = background
        if background {
            scheduleNotifications()
        } else {
            cancelNotifications()
            tick(Date())
        }
    }

    private func scheduleNotifications() {
        #if canImport(UserNotifications)
        cancelNotifications()
        guard started, !ended, !paused, !isFree else { return }
        let center = UNUserNotificationCenter.current()
        let now = Date()
        var at = phaseEnd
        var index = phaseIndex + 1
        var used = 0
        while used < Self.maxNotifications {
            let content = UNMutableNotificationContent()
            if index < phases.count {
                let phase = phases[index]
                content.title = Self.notificationTitle(phase.kind)
                content.body = "\(phase.minutes) min. " + Self.notificationBody(phase.kind)
            } else {
                content.title = "Session complete"
                content.body = "Open Telos for the short check-in."
            }
            content.sound = .default
            let interval = at.timeIntervalSince(now)
            if interval >= 1 {
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
                let request = UNNotificationRequest(identifier: Self.notificationIds[used], content: content,
                                                    trigger: trigger)
                center.add(request) { _ in }
                used += 1
            }
            guard index < phases.count else { break }
            at = at.addingTimeInterval(TimeInterval(phases[index].minutes * 60))
            index += 1
        }
        #endif
    }

    private func cancelNotifications() {
        #if canImport(UserNotifications)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: Self.notificationIds)
        center.removeDeliveredNotifications(withIdentifiers: Self.notificationIds)
        #endif
    }

    static func notificationTitle(_ kind: StudyPhaseKind) -> String {
        switch kind {
        case .work: return "Back to focus"
        case .shortBreak: return "Break time"
        case .longBreak: return "Long break"
        }
    }

    static func notificationBody(_ kind: StudyPhaseKind) -> String {
        switch kind {
        case .work: return "The next block starts now."
        case .shortBreak: return "Away from the screen if you can."
        case .longBreak: return "Stand up, move, get some daylight."
        }
    }
}

// MARK: - The screen

/// The full-screen study timer, then the check-in.
@MainActor
struct StudySessionView: View {
    @Environment(\.appModelRef) private var modelRef
    private var model: AppModel { requireAppModel(modelRef) }
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var runner: LearnSessionRunner
    private let onClose: () -> Void

    init(plan: LearnPlan, onClose: @escaping () -> Void) {
        _runner = StateObject(wrappedValue: LearnSessionRunner(plan: plan))
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            TelosColor.diagField.ignoresSafeArea()
            content
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            model.startRealtimeHR()
            ScreenIdle.keepAwake(true)
            runner.start(model: model)
        }
        .onDisappear {
            runner.tearDown()
            model.stopRealtimeHR()
            ScreenIdle.keepAwake(false)
        }
        .onChangeCompat(of: scenePhase == .background) { background in
            runner.sceneDidChange(background: background)
        }
        .onChangeCompat(of: runner.discarded) { discarded in
            if discarded { onClose() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let record = runner.record {
            StudyFeedbackView(record: record, onDone: onClose)
        } else {
            LearnRunningPane(runner: runner)
        }
    }
}

/// The running timer: phase, countdown, what is next, the heart, a suggestion, the controls.
@MainActor
private struct LearnRunningPane: View {
    @ObservedObject var runner: LearnSessionRunner
    @State private var confirmEnd = false

    private var tint: Color {
        if runner.isFree { return TelosColor.violetInk }
        switch runner.currentKind {
        case .work: return TelosColor.violetInk
        case .shortBreak: return TelosColor.restBright
        case .longBreak: return TelosColor.teal
        }
    }

    var body: some View {
        VStack(spacing: TelosSpace.l) {
            Spacer(minLength: TelosSpace.l)
            VStack(spacing: TelosSpace.s) {
                Text(verbatim: runner.phaseWord)
                    .font(TelosType.diagnosticS)
                    .tracking(TelosType.Tracking.diagnosticS)
                    .foregroundStyle(tint)
                Text(verbatim: runner.blockLine)
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.onDarkSecondary)
            }
            LearnClockText(face: runner.clock)
            if !runner.nextLine.isEmpty {
                Text(verbatim: runner.nextLine)
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.onDarkTertiary)
            }
            if !runner.isFree && runner.currentKind != .work {
                Text("Away from the screen if you can: stand up, move, look outside.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.onDarkSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LearnVitalsLine()
            if let suggestion = runner.suggestion {
                LearnSuggestionBanner(kind: suggestion,
                                      onBreak: { runner.takeBreak() },
                                      onDismiss: { runner.dismissSuggestion() })
            }
            Spacer(minLength: TelosSpace.l)
            LearnControls(runner: runner, onEnd: { confirmEnd = true })
        }
        .padding(.horizontal, TelosSpace.xl)
        .padding(.vertical, TelosSpace.l)
        .frame(maxWidth: 560)
        .confirmationDialog(Text("End this session?"), isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End session", role: .destructive) { runner.end() }
            Button("Keep going", role: .cancel) {}
        }
    }
}

/// The big figure — the only view that redraws every second.
@MainActor
private struct LearnClockText: View {
    let face: LearnClockFace

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            Text(verbatim: LearnFormat.clock(seconds(at: context.date)))
                .font(.system(size: 84, weight: .thin, design: .rounded).monospacedDigit())
                .foregroundStyle(TelosColor.onDarkPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .accessibilityLabel(Text("Time"))
    }

    private func seconds(at now: Date) -> TimeInterval {
        switch face {
        case .countdown(let until):
            return max(0, until.timeIntervalSince(now).rounded(.up))
        case .countUp(let base, let since):
            return base + max(0, now.timeIntervalSince(since))
        case .frozen(let seconds):
            return seconds
        }
    }
}

/// The live heart rate and the stress word, each fed on its own (the screen around them stays still).
@MainActor
private struct LearnVitalsLine: View {
    @Environment(\.appModelRef) private var modelRef
    @State private var bpm: Int?
    @State private var stress: Double?

    var body: some View {
        HStack(spacing: TelosSpace.l) {
            HStack(spacing: TelosSpace.xs) {
                Image(systemName: "heart.fill")
                    .font(TelosType.glyphRow)
                    .foregroundStyle(TelosColor.heart)
                    .accessibilityHidden(true)
                Text(verbatim: bpm.map { "\($0) bpm" } ?? "No live heart rate")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.onDarkSecondary)
            }
            if let stress {
                Text(verbatim: "Stress " + LiveStressMonitor.bandWord(stress).lowercased())
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.onDarkTertiary)
            }
        }
        .accessibilityElement(children: .combine)
        .onReceive(bpmPublisher) { value in
            if bpm != value { bpm = value }
        }
        .task { await pollStress() }
    }

    private var bpmPublisher: AnyPublisher<Int?, Never> {
        guard let model = resolvedAppModel(modelRef) else { return Empty().eraseToAnyPublisher() }
        return model.$bpm.removeDuplicates().eraseToAnyPublisher()
    }

    /// The stress reading changes on a scale of minutes; every 30 s is plenty.
    private func pollStress() async {
        while !Task.isCancelled {
            let now = LiveStressMonitor.shared.current
            if stress != now { stress = now }
            try? await Task.sleep(nanoseconds: 30_000_000_000)
        }
    }
}

/// A break suggestion from the heart — worded as an offer, never a command.
@MainActor
private struct LearnSuggestionBanner: View {
    let kind: StudyBreakSuggestion
    let onBreak: () -> Void
    let onDismiss: () -> Void

    private var message: String {
        switch kind {
        case .heartRateHigh:
            return "Your heart rate has stayed well above your resting rate for five minutes. A short break might help, if it suits you."
        case .rmssdLow:
            return "Your heart-rate variability has stayed below your usual daytime level for ten minutes. A short break might help, if it suits you."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            HStack(spacing: TelosSpace.xs) {
                Image(systemName: "cup.and.saucer.fill")
                    .font(TelosType.glyphRow)
                    .accessibilityHidden(true)
                Text("Suggest break").telosScale()
            }
            .foregroundStyle(TelosColor.warning)
            Text(verbatim: message)
                .font(TelosType.footnote)
                .foregroundStyle(TelosColor.onDarkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: TelosSpace.m) {
                Button(action: onBreak) {
                    Text("Take a break")
                        .font(TelosType.subhead.weight(.semibold))
                        .foregroundStyle(TelosColor.onDarkPrimary)
                        .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                        .background(Capsule(style: .continuous).fill(TelosColor.warning.opacity(0.25)))
                }
                .buttonStyle(TelosPressButtonStyle())
                Button(action: onDismiss) {
                    Text("Keep going")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.onDarkSecondary)
                        .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                }
                .buttonStyle(TelosPressButtonStyle())
            }
        }
        .padding(TelosSpace.m)
        .background(RoundedRectangle(cornerRadius: TelosRadius.tile, style: .continuous)
            .fill(TelosColor.warning.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: TelosRadius.tile, style: .continuous)
            .strokeBorder(TelosColor.warning.opacity(0.35), lineWidth: TelosStroke.line))
    }
}

/// Pause / Resume, Skip, +5 min (work only), End.
@MainActor
private struct LearnControls: View {
    @ObservedObject var runner: LearnSessionRunner
    let onEnd: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: TelosSpace.l) {
            control(runner.paused ? "play.fill" : "pause.fill", runner.paused ? "Resume" : "Pause") {
                runner.togglePause()
            }
            if !runner.isFree {
                control("forward.end.fill", "Skip") { runner.skip() }
            }
            if !runner.isFree && runner.currentKind == .work {
                control("plus", "+5 min") { runner.extendWork() }
            }
            control("stop.fill", "End", action: onEnd)
        }
    }

    private func control(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: TelosSpace.xs) {
                Image(systemName: icon)
                    .font(TelosType.glyphControl)
                    .foregroundStyle(TelosColor.onDarkPrimary)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(Color.white.opacity(0.10)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: TelosStroke.line))
                Text(verbatim: title)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.onDarkSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityLabel(Text(verbatim: title))
    }
}

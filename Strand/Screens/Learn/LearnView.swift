import SwiftUI
import Combine
import StrandAnalytics
import StrandDesign

// LearnView.swift — Learn, the study timer's hub (opened from the Focus tab).
//
// FIVE CARDS, each a DIRECT child of one LazyVStack (a wrapping eager VStack is what made other tabs
// stutter): today's guideline, start a session, the stats, the recent sessions, and what the science says.
//
// THE GUIDELINE IS A GUIDELINE. "X h possible today" is the calibrated capacity scaled by last night's
// sleep, the week's sleep, today's Charge and today's Effort — labelled as exactly that. It never claims to
// measure focus or fatigue, and nothing here says 25/5 is the best rhythm (it is a convention with modest
// evidence; see the science card).
//
// COST: the figures are rebuilt only when the session log or the calibration changes (`revision`,
// `$state`); the day's context is read once (`LearnDayContextLoader`, cached). `body` only formats.

/// A session about to run: the mode, its phases (empty for free) and the optional subject.
struct LearnPlan: Identifiable, Equatable {
    let id = UUID()
    let mode: StudyMode
    let phases: [StudyPhase]
    let note: String?
}

/// The hub's figures, rebuilt from the log when it changes (never in `body`).
struct LearnSnapshot {
    var todayMinutes: Double = 0
    /// Minutes per week, the last 8 weeks, oldest first (the last is this week).
    var weekly: [Double] = []
    var streak = 0
    var best = 0
    /// Mean focus rating (1–7) of the check-ins in the last 14 days.
    var avgFocus14: Double?
    var sessionsThisWeek = 0
    /// The newest sessions first, at most 10.
    var recent: [StudySessionRecord] = []

    var weekMinutes: Double { weekly.last ?? 0 }

    static let empty = LearnSnapshot()

    /// The figures for `now` from the stored sessions.
    static func build(sessions: [StudySessionRecord], now: Date) -> LearnSnapshot {
        let today = Repository.localDayKey(now)
        let byDay = StudySessionLog.minutesByDay(sessions)
        var s = LearnSnapshot()
        s.todayMinutes = byDay[today] ?? 0
        s.weekly = StudyStats.weeklyMinutes(minutesByDay: byDay, today: today, weeks: 8)
        s.streak = StudyStats.streakDays(minutesByDay: byDay, today: today)
        s.best = StudyStats.bestStreakDays(minutesByDay: byDay)
        let from14 = Repository.localDayKey(now.addingTimeInterval(-13 * 86_400))
        let ratings: [Int] = sessions.filter { $0.day >= from14 }.compactMap { $0.feedback?.focus }
        if !ratings.isEmpty {
            s.avgFocus14 = Double(ratings.reduce(0, +)) / Double(ratings.count)
        }
        if let monday = WeeklyDigestEngine.mondayOfWeek(containing: today) {
            s.sessionsThisWeek = sessions.filter { $0.day >= monday }.count
        }
        s.recent = Array(sessions.suffix(10).reversed())
        return s
    }
}

/// The Learn hub.
@MainActor
struct LearnView: View {
    @Environment(\.appModelRef) private var modelRef
    private var model: AppModel { requireAppModel(modelRef) }

    @AppStorage("study.mode") private var modeRaw: String = StudyMode.classic.rawValue
    @AppStorage("study.blocks") private var blocks: Int = 4
    @State private var subject = ""
    /// Seeded from the store by `.onReceive($state)` on appear (the publisher replays its current value).
    @State private var calibration: StudyCalibrationStore.State = .initial
    @State private var snapshot: LearnSnapshot = .empty
    @State private var context: StudyDayContext?
    @State private var budget: StudyBudget?
    @State private var plan: LearnPlan?

    /// Asked once, from the first tap on Start (never from a screen appearing by itself).
    private static let notificationAskedKey = "study.notificationAsked"

    private var mode: StudyMode { StudyMode(rawValue: modeRaw) ?? .classic }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TelosSpace.cardGap) {
                LearnTodayCard(budget: budget, studiedMinutes: snapshot.todayMinutes,
                               daysWithFeedback: calibration.daysWithFeedback)
                LearnStartCard(modeRaw: $modeRaw, blocks: $blocks, subject: $subject,
                               adaptiveMinutes: calibration.adaptiveWorkMinutes, onStart: { start() })
                LearnStatsCard(snapshot: snapshot)
                if !snapshot.recent.isEmpty {
                    LearnRecentCard(sessions: snapshot.recent)
                }
                LearnScienceCard()
            }
            .padding(.horizontal, TelosSpace.pageGutter)
            .padding(.vertical, TelosSpace.l)
        }
        .tabBarClearance()   // ends above the floating tab bar
        .background(TelosColor.groundGradient.ignoresSafeArea())
        .navigationTitle(Text("Learn"))
        .task { await load() }
        // Both publishers replay their current value on subscribe, which seeds the figures on appear.
        .onReceive(StudySessionLog.shared.$revision) { _ in rebuild() }
        .onReceive(StudyCalibrationStore.shared.$state) { state in
            calibration = state
            rebuildBudget()
        }
        .learnSessionCover(item: $plan)
    }

    // MARK: Figures

    private func load() async {
        let log = StudySessionLog.shared
        StudyCalibrationStore.shared.recalibrate(sessions: log.sessions, today: Repository.localDayKey(Date()))
        context = await LearnDayContextLoader.context(repo: model.repo)
        rebuildBudget()
    }

    private func rebuild() {
        snapshot = LearnSnapshot.build(sessions: StudySessionLog.shared.sessions, now: Date())
        rebuildBudget()
    }

    private func rebuildBudget() {
        guard var ctx = context else { return }
        ctx.studiedTodayMinutes = snapshot.todayMinutes
        budget = StudyCalibrationStore.shared.budget(context: ctx)
    }

    // MARK: Start

    private func start() {
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: Self.notificationAskedKey) {
            defaults.set(true, forKey: Self.notificationAskedKey)
            // From the user's tap on Start — see NotificationPermission. The phase-end banners are the backup
            // for a locked phone; the session runs without them.
            Task { _ = await NotificationPermission.requestFromUserAction() }
        }
        let chosen = mode
        let phases: [StudyPhase]
        if chosen == .free {
            phases = []
        } else {
            phases = StudyTimer.phases(mode: chosen, adaptiveWorkMinutes: calibration.adaptiveWorkMinutes,
                                       blocks: min(max(blocks, 1), 8))
        }
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let note: String? = trimmed.isEmpty ? nil : String(trimmed.prefix(StudySessionRecord.maxNoteLength))
        TelosHaptics.play(.commit)
        plan = LearnPlan(mode: chosen, phases: phases, note: note)
    }
}

// MARK: - Presenting the session

private extension View {
    /// The session runner: full screen on iOS (the phone is the timer while it runs), a sheet on macOS where
    /// `fullScreenCover` does not exist.
    @ViewBuilder
    func learnSessionCover(item: Binding<LearnPlan?>) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: item) { plan in
            StudySessionView(plan: plan, onClose: { item.wrappedValue = nil })
        }
        #else
        self.sheet(item: item) { plan in
            StudySessionView(plan: plan, onClose: { item.wrappedValue = nil })
                .frame(minWidth: 420, minHeight: 640)
        }
        #endif
    }
}

// MARK: - (a) Today

/// Today's guideline: the ring of hours done against it, what is left, and why it is lower than usual.
@MainActor
private struct LearnTodayCard: View {
    let budget: StudyBudget?
    let studiedMinutes: Double
    let daysWithFeedback: Int

    private var confidence: TelosConfidence {
        guard let budget, budget.calibrating else { return .solid }
        return .calibrating(done: min(daysWithFeedback, StudyCapacity.calibrationDays),
                            total: StudyCapacity.calibrationDays)
    }

    private var headline: String {
        guard let budget else { return "Reading your day\u{2026}" }
        return "\(LearnFormat.hours(budget.totalHours)) possible today"
    }

    private var doneLine: String {
        let done = "Done \(LearnFormat.minutes(studiedMinutes))"
        guard let budget else { return done }
        return done + " \u{00B7} \(LearnFormat.minutes(budget.remainingHours * 60)) left"
    }

    var body: some View {
        StrandCard(tint: TelosColor.violet) {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                HStack(alignment: .center, spacing: TelosSpace.m) {
                    TelosRing(value: studiedMinutes / 60,
                              scale: max(budget?.totalHours ?? 1, 0.5),
                              color: TelosColor.violet,
                              diameter: 92,
                              format: TelosFormat.decimal(1),
                              unit: "h",
                              caption: Text("DONE"),
                              captionColor: TelosColor.violetInk,
                              confidence: confidence,
                              accessibilityLabel: Text("Hours studied today"))
                        .frame(width: 100, height: 100)
                    VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                        PGOverline("Today", ink: TelosColor.violetInk)
                        Text(verbatim: headline)
                            .font(TelosType.title2)
                            .foregroundStyle(TelosColor.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: doneLine)
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                if let budget {
                    LearnFactorLines(factors: budget.factors)
                    if budget.calibrating {
                        Text("Calibrating \u{2014} sessions may run a little over on purpose.")
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.violetInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("A guideline from your sleep, today's load and your feedback")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The factors that lowered today's guideline, one small line each.
@MainActor
private struct LearnFactorLines: View {
    let factors: [StudyBudgetFactor]

    var body: some View {
        VStack(alignment: .leading, spacing: TelosSpace.xs) {
            if factors.isEmpty {
                Text("No reductions today")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
            } else {
                ForEach(Array(factors.enumerated()), id: \.offset) { _, factor in
                    HStack(spacing: TelosSpace.s) {
                        Image(systemName: "arrow.down.right")
                            .font(TelosType.glyphChevron)
                            .foregroundStyle(TelosColor.textTertiary)
                            .accessibilityHidden(true)
                        Text(verbatim: factor.label)
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textSecondary)
                        Spacer(minLength: TelosSpace.s)
                        // A cap (the workday's end) scales nothing, so it carries no multiplier.
                        if factor.multiplier != 1 {
                            Text(verbatim: "\u{00D7}" + String(format: "%.2f", factor.multiplier))
                                .font(TelosType.scaleNumber)
                                .foregroundStyle(TelosColor.textTertiary)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - (b) Start

/// The mode chips, the blocks stepper, the subject and the Start button.
@MainActor
private struct LearnStartCard: View {
    @Binding var modeRaw: String
    @Binding var blocks: Int
    @Binding var subject: String
    let adaptiveMinutes: Int
    let onStart: () -> Void

    private var mode: StudyMode { StudyMode(rawValue: modeRaw) ?? .classic }

    private var adaptiveBreak: Int { max(5, Int((Double(adaptiveMinutes) / 5).rounded())) }

    private var summary: String {
        switch mode {
        case .free:
            return "Start and stop as you like. No phases, no cues."
        case .classic:
            return "\(blocks) \u{00D7} 25 min with 5 min breaks, a 15 min break after every 4th."
        case .deep:
            return "\(blocks) \u{00D7} 50 min with 10 min breaks, a 20 min break after every 2nd."
        case .adaptive:
            return "\(blocks) \u{00D7} \(adaptiveMinutes) min with \(adaptiveBreak) min breaks. The length follows your check-ins, 5 min at a time."
        }
    }

    var body: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                PGOverline("Start a session", ink: TelosColor.violetInk)
                VStack(alignment: .leading, spacing: TelosSpace.xs) {
                    HStack(spacing: TelosSpace.xs) {
                        chip(.classic, "Classic 25/5")
                        chip(.deep, "Deep 50/10")
                    }
                    HStack(spacing: TelosSpace.xs) {
                        chip(.adaptive, "Adaptive \(adaptiveMinutes)")
                        chip(.free, "Free")
                    }
                }
                Text(verbatim: summary)
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if mode != .free {
                    Stepper(value: $blocks, in: 1...8) {
                        Text(verbatim: "Blocks: \(blocks)")
                            .font(TelosType.body)
                            .foregroundStyle(TelosColor.textPrimary)
                    }
                }
                TextField("Subject (optional)", text: $subject)
                    .textFieldStyle(.plain)
                    .font(TelosType.body)
                    .foregroundStyle(TelosColor.textPrimary)
                    .padding(.horizontal, TelosSpace.m)
                    .frame(minHeight: TelosSpace.hitTarget)
                    .background(RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                        .fill(TelosColor.surfaceInset))
                    .onChangeCompat(of: subject) { value in
                        if value.count > StudySessionRecord.maxNoteLength {
                            subject = String(value.prefix(StudySessionRecord.maxNoteLength))
                        }
                    }
                startButton
            }
        }
    }

    private func chip(_ value: StudyMode, _ title: String) -> some View {
        TelosChip(verbatim: title, isOn: mode == value) { modeRaw = value.rawValue }
    }

    private var startButton: some View {
        Button(action: onStart) {
            HStack(spacing: TelosSpace.s) {
                Image(systemName: "play.fill")
                    .font(TelosType.glyphControl)
                    .accessibilityHidden(true)
                Text("Start")
                    .font(TelosType.headline)
            }
            .foregroundStyle(Color.white)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Capsule(style: .continuous).fill(TelosColor.violet))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityHint(Text("Starts the study timer full screen"))
    }
}

// MARK: - (c) Stats

/// This week, the last 8 weeks, the streaks and the average focus rating.
@MainActor
private struct LearnStatsCard: View {
    let snapshot: LearnSnapshot

    var body: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                PGOverline("Your studying")
                if !snapshot.weekly.isEmpty {
                    LearnWeekBars(minutes: snapshot.weekly)
                        // Tap: the same 8 weeks as a scrubbable line, each week at its Monday.
                        .chartDetail(title: "Hours per week", unit: "h", decimals: 1, tint: TelosColor.violet,
                                     series: LearnWeekBars.series(snapshot.weekly, now: Date()))
                    Text("Hours per week, the last 8 weeks. The right-most bar is this week.")
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                tiles
            }
        }
    }

    private var tiles: some View {
        let none = Text("No session yet")
        return TelosTileGrid(minTileWidth: 120, maxColumns: 2) {
            TelosMetricTile("This week", value: snapshot.weekMinutes / 60, unit: "h",
                            format: TelosFormat.decimal(1), icon: "calendar", iconTint: TelosColor.violetInk)
            TelosMetricTile("Sessions", value: Double(snapshot.sessionsThisWeek), unit: "this wk",
                            icon: "book.closed", iconTint: TelosColor.violetInk)
            TelosMetricTile("Streak", value: Double(snapshot.streak), unit: "d",
                            absentReason: none, icon: "flame", iconTint: TelosColor.magenta)
            TelosMetricTile("Best", value: Double(snapshot.best), unit: "d",
                            absentReason: none, icon: "crown", iconTint: TelosColor.violetInk)
            TelosMetricTile("Avg focus, 14 d", value: snapshot.avgFocus14, unit: "/ 7",
                            format: TelosFormat.decimal(1), absentReason: Text("No check-ins yet"),
                            icon: "scope", iconTint: TelosColor.violetInk)
        }
    }
}

/// Eight plain bars (no chart framework: eight shapes cost nothing).
@MainActor
private struct LearnWeekBars: View {
    let minutes: [Double]

    private var top: Double { max(minutes.max() ?? 0, 60) }

    /// The bars as dated points (each week at its Monday, in hours), for the tap-through chart.
    nonisolated static func series(_ minutes: [Double], now: Date) -> [ChartSeriesPoint] {
        guard let monday = WeeklyDigestEngine.mondayOfWeek(containing: Repository.localDayKey(now)),
              let thisWeek = ChartSeriesPoint.dayDate(monday) else { return [] }
        let n = minutes.count
        return minutes.enumerated().compactMap { i, m in
            Calendar.current.date(byAdding: .day, value: -7 * (n - 1 - i), to: thisWeek)
                .map { ChartSeriesPoint(date: $0, value: m / 60) }
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: TelosSpace.xs) {
            ForEach(Array(minutes.enumerated()), id: \.offset) { index, value in
                bar(value, current: index == minutes.count - 1)
            }
        }
        .frame(height: 96, alignment: .bottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Hours per week"))
        .accessibilityValue(Text(verbatim: minutes.map { String(format: "%.1f", $0 / 60) }.joined(separator: ", ")))
    }

    private func bar(_ value: Double, current: Bool) -> some View {
        let height: CGFloat = max(2, CGFloat(value / top) * 72)
        return VStack(spacing: TelosSpace.xxs) {
            Spacer(minLength: 0)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(current ? TelosColor.violet : TelosColor.violetInk.opacity(0.4))
                .frame(height: height)
            Text(verbatim: value > 0 ? String(format: "%.1f", value / 60) : "0")
                .font(TelosType.scaleNumber)
                .foregroundStyle(current ? TelosColor.violetInk : TelosColor.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - (d) Recent sessions

/// The last ten sessions: when, mode, minutes, average heart rate and the check-in.
@MainActor
private struct LearnRecentCard: View {
    let sessions: [StudySessionRecord]

    var body: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.xs) {
                PGOverline("Recent sessions")
                ForEach(Array(sessions.enumerated()), id: \.element.id) { index, record in
                    if index > 0 { TelosListDivider(leadingInset: 0) }
                    LearnSessionRow(record: record)
                }
            }
        }
    }
}

/// One past session.
@MainActor
private struct LearnSessionRow: View {
    let record: StudySessionRecord

    private var when: String {
        record.start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }

    private var detail: String {
        var parts: [String] = [LearnFormat.modeName(record.mode)]
        if let hr = record.meanBpm { parts.append("\(Int(hr.rounded())) bpm avg") }
        if let focus = record.feedback?.focus { parts.append("focus \(focus)/7") }
        if let fatigue = record.feedback?.fatigue { parts.append("tired \(fatigue)/100") }
        return parts.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: TelosSpace.s) {
            VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                Text(verbatim: when)
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: detail)
                    .font(TelosType.scaleNumber)
                    .foregroundStyle(TelosColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = record.note, !note.isEmpty {
                    Text(verbatim: note)
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: TelosSpace.s)
            Text(verbatim: LearnFormat.minutes(record.workMinutes))
                .font(TelosType.numeralXS)
                .foregroundStyle(TelosColor.textPrimary)
        }
        .frame(minHeight: 36)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - (e) What the science says

/// Six plain lines from the evidence behind Learn, folded away by default.
@MainActor
private struct LearnScienceCard: View {
    @State private var expanded = false

    private static let lines: [String] = [
        "Fixed breaks (like 25/5) left students less tired and more focused than breaks taken whenever, with the same output in less time. No study shows 25/5 is the best length.",
        "Short breaks lift energy and mood more than output. Take them away from the phone: stand up, move, look outside.",
        "Sleep matters most. A short night costs attention the next day, which is why the guideline drops after one.",
        "Spread study over days and test yourself instead of rereading. Spacing and retrieval practice have the strongest evidence of any study technique.",
        "The adaptive block follows your check-ins, not your heart, and changes by at most 5 minutes a session.",
        "Heart rate and HRV are shown against your own baseline. They can suggest a break; they do not measure focus or fatigue.",
    ]

    var body: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                Button {
                    TelosHaptics.play(.select)
                    withAnimation(TelosMotion.fade) { expanded.toggle() }
                } label: {
                    HStack(spacing: TelosSpace.s) {
                        Image(systemName: "graduationcap")
                            .font(TelosType.glyphRow)
                            .foregroundStyle(TelosColor.violetInk)
                            .accessibilityHidden(true)
                        Text("What the science says")
                            .font(TelosType.headline)
                            .foregroundStyle(TelosColor.textPrimary)
                        Spacer(minLength: TelosSpace.s)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(TelosType.glyphChevron)
                            .foregroundStyle(TelosColor.textTertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: TelosSpace.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TelosPressButtonStyle())
                if expanded {
                    VStack(alignment: .leading, spacing: TelosSpace.s) {
                        ForEach(Array(Self.lines.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
                                Circle()
                                    .fill(TelosColor.violetInk)
                                    .frame(width: 5, height: 5)
                                    .accessibilityHidden(true)
                                Text(verbatim: line)
                                    .font(TelosType.footnote)
                                    .foregroundStyle(TelosColor.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
    }
}

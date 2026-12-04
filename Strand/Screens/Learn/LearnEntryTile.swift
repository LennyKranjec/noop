import SwiftUI
import Combine
import StrandAnalytics
import StrandDesign

// LearnEntryTile.swift — the one-row way into Learn, at the top of the Focus tab.
//
// CHEAP BY DESIGN. The Focus tab is the screen that stuttered, so this row does no work in `body`: the
// line under the title is composed once in `.task` (today's context comes from `LearnDayContextLoader`,
// cached for ten minutes) and again only when the session log changes (`StudySessionLog.revision`). A
// wearer who has never studied here gets a fixed line and no repository read at all.

/// The Focus tab's row into Learn: book icon, "Learn", today's guideline, done and streak, chevron.
@MainActor
struct LearnEntryTile: View {
    @Environment(\.appModelRef) private var modelRef
    @State private var context: StudyDayContext?
    @State private var line: String = LearnFormat.idleLine

    var body: some View {
        NavigationLink {
            LearnView()
        } label: {
            TelosListRow("Learn",
                         subtitle: LocalizedStringKey(line),
                         systemImage: "book.fill",
                         iconTint: TelosColor.violetInk,
                         showsChevron: true)
        }
        .buttonStyle(TelosRowButtonStyle())
        .frostedCardSurface()
        .accessibilityHint(Text("Opens the study timer"))
        .task { await load() }
        .onReceive(StudySessionLog.shared.$revision.dropFirst()) { _ in compose() }
    }

    private func load() async {
        let log = StudySessionLog.shared
        guard !log.sessions.isEmpty, let model = resolvedAppModel(modelRef) else {
            compose()
            return
        }
        StudyCalibrationStore.shared.recalibrate(sessions: log.sessions, today: Repository.localDayKey(Date()))
        context = await LearnDayContextLoader.context(repo: model.repo)
        compose()
    }

    private func compose() {
        let sessions = StudySessionLog.shared.sessions
        guard !sessions.isEmpty else {
            line = LearnFormat.idleLine
            return
        }
        let today = Repository.localDayKey(Date())
        let byDay = StudySessionLog.minutesByDay(sessions)
        let studied = byDay[today] ?? 0
        var budget: StudyBudget?
        if var ctx = context {
            ctx.studiedTodayMinutes = studied
            budget = StudyCalibrationStore.shared.budget(context: ctx)
        }
        let streak = StudyStats.streakDays(minutesByDay: byDay, today: today)
        line = LearnFormat.tileLine(budgetHours: budget?.totalHours, studiedMinutes: studied, streak: streak)
    }
}

/// Learn's number formats, shared by the tile, the hub, the session and the morning brief.
enum LearnFormat {
    /// The tile's line for a wearer who has not studied here yet.
    static let idleLine = "Focus blocks, breaks and a daily study guideline"

    /// "2.5 h" — rounded to the half hour (a guideline, not a measurement).
    static func hours(_ value: Double) -> String {
        guard value.isFinite else { return "\u{2014}" }
        let half = (max(0, value) * 2).rounded() / 2
        if half == half.rounded() { return "\(Int(half)) h" }
        return String(format: "%.1f h", half)
    }

    /// "1 h 10 m", "45 m", "2 h".
    static func minutes(_ value: Double) -> String {
        guard value.isFinite else { return "\u{2014}" }
        let total = Int(max(0, value).rounded())
        let h = total / 60
        let m = total % 60
        if h == 0 { return "\(m) m" }
        if m == 0 { return "\(h) h" }
        return "\(h) h \(m) m"
    }

    /// "12:05" or "1:02:05" for a clock face.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    /// "2.5 h possible today · 1 h 10 m done · streak 4 d" — the parts that have something to say.
    static func tileLine(budgetHours: Double?, studiedMinutes: Double, streak: Int) -> String {
        var parts: [String] = []
        if let budgetHours { parts.append("\(hours(budgetHours)) possible today") }
        if studiedMinutes >= 1 { parts.append("\(minutes(studiedMinutes)) done") }
        if streak > 0 { parts.append("streak \(streak) d") }
        return parts.isEmpty ? idleLine : parts.joined(separator: " \u{00B7} ")
    }

    /// The mode's name on a chip and in the session list.
    static func modeName(_ mode: StudyMode) -> String {
        switch mode {
        case .classic: return "Classic"
        case .deep: return "Deep"
        case .adaptive: return "Adaptive"
        case .free: return "Free"
        }
    }
}

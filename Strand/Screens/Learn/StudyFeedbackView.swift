import SwiftUI
import StrandAnalytics
import StrandDesign

// StudyFeedbackView.swift — the check-in after a Learn session: under ten seconds, every question optional.
//
// THREE QUESTIONS (research.md §6): mental fatigue on a 0–100 slider, how well the wearer could concentrate
// on a 1–7 scale, and — only for a session ending in the evening — the Karolinska Sleepiness Scale (1–9).
// An untouched question is stored as nil, never as the slider's resting position.
//
// WHAT SAVING DOES: the check-in (and the note) go onto the stored session; an adaptive session moves the
// next block length (`StudyTimer.nextAdaptiveWorkMinutes`, at most 5 min); the day counts towards the end of
// calibration. The capacity itself is folded in later, once the day is over (`StudyCalibrationStore`).

/// The post-session check-in. `onDone` closes the session screen (after Save or Skip).
@MainActor
struct StudyFeedbackView: View {
    @Environment(\.appModelRef) private var modelRef

    let record: StudySessionRecord
    let onDone: () -> Void

    @State private var fatigue: Double = 50
    @State private var fatigueTouched = false
    @State private var focus: Int?
    @State private var sleepiness: Int?
    @State private var note: String
    @State private var saving = false

    init(record: StudySessionRecord, onDone: @escaping () -> Void) {
        self.record = record
        self.onDone = onDone
        _note = State(initialValue: record.note ?? "")
    }

    /// KSS only for a session that ends in the evening or the night (19:00–05:00).
    private var asksSleepiness: Bool {
        let hour = Calendar.current.component(.hour, from: record.end)
        return hour >= 19 || hour < 5
    }

    private var hasAnswer: Bool {
        fatigueTouched || focus != nil || sleepiness != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TelosSpace.xl) {
                header
                fatigueQuestion
                LearnScaleQuestion(title: "How well could you concentrate?",
                                   range: 1...7,
                                   lowLabel: "Not at all",
                                   highLabel: "Very well",
                                   selection: $focus)
                if asksSleepiness {
                    LearnScaleQuestion(title: "How sleepy are you right now?",
                                       range: 1...9,
                                       lowLabel: "Extremely alert",
                                       highLabel: "Fighting sleep",
                                       selection: $sleepiness)
                }
                noteField
                buttons
            }
            .padding(.horizontal, TelosSpace.xl)
            .padding(.vertical, TelosSpace.xl)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Parts

    private var header: some View {
        VStack(alignment: .leading, spacing: TelosSpace.xs) {
            Text("SESSION DONE").telosScale()
                .foregroundStyle(TelosColor.violetInk)
            Text(verbatim: "\(LearnFormat.minutes(record.workMinutes)) studied")
                .font(TelosType.title)
                .foregroundStyle(TelosColor.onDarkPrimary)
            Text("A few quick questions. Each one is optional.")
                .font(TelosType.subhead)
                .foregroundStyle(TelosColor.onDarkSecondary)
        }
    }

    private var fatigueQuestion: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("How mentally tired do you feel right now?")
                    .font(TelosType.headline)
                    .foregroundStyle(TelosColor.onDarkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: TelosSpace.s)
                Text(verbatim: fatigueTouched ? "\(Int(fatigue.rounded()))" : "\u{2014}")
                    .font(TelosType.numeralS)
                    .foregroundStyle(fatigueTouched ? TelosColor.violetInk : TelosColor.onDarkTertiary)
            }
            Slider(value: $fatigue, in: 0...100, step: 1, onEditingChanged: { editing in
                if editing { fatigueTouched = true }
            })
            .tint(TelosColor.violet)
            // Also VoiceOver's adjust action, which moves the value without an editing gesture.
            .onChangeCompat(of: fatigue) { _ in
                if !fatigueTouched { fatigueTouched = true }
            }
            .accessibilityLabel(Text("Mental tiredness, 0 to 100"))
            HStack {
                Text("Not at all")
                Spacer(minLength: TelosSpace.s)
                Text("Completely exhausted")
            }
            .font(TelosType.caption)
            .foregroundStyle(TelosColor.onDarkTertiary)
        }
    }

    private var noteField: some View {
        VStack(alignment: .leading, spacing: TelosSpace.xs) {
            Text("Note (optional)")
                .font(TelosType.footnote)
                .foregroundStyle(TelosColor.onDarkSecondary)
            TextField("Subject, chapter, anything", text: $note)
                .textFieldStyle(.plain)
                .font(TelosType.body)
                .foregroundStyle(TelosColor.onDarkPrimary)
                .padding(.horizontal, TelosSpace.m)
                .frame(minHeight: TelosSpace.hitTarget)
                .background(RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                    .fill(Color.white.opacity(0.08)))
                .onChangeCompat(of: note) { value in
                    if value.count > StudySessionRecord.maxNoteLength {
                        note = String(value.prefix(StudySessionRecord.maxNoteLength))
                    }
                }
        }
    }

    private var buttons: some View {
        VStack(spacing: TelosSpace.s) {
            Button { save() } label: {
                Text("Save")
                    .font(TelosType.headline)
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Capsule(style: .continuous).fill(TelosColor.violet))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(TelosPressButtonStyle())
            .disabled(saving)
            Button { skip() } label: {
                Text("Skip")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.onDarkSecondary)
                    .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
            }
            .buttonStyle(TelosPressButtonStyle())
            .disabled(saving)
        }
    }

    // MARK: Saving

    private var trimmedNote: String? {
        let t = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(StudySessionRecord.maxNoteLength))
    }

    private func save() {
        guard !saving else { return }
        saving = true
        let answered = hasAnswer
        let feedback: StudyFeedback? = answered
            ? StudyFeedback(fatigue: fatigueTouched ? Int(fatigue.rounded()) : nil,
                            focus: focus,
                            sleepiness: asksSleepiness ? sleepiness : nil)
            : nil
        let noteText = trimmedNote
        let rec = record
        let repo = resolvedAppModel(modelRef)?.repo
        Task {
            let log = StudySessionLog.shared
            await log.updateFeedback(id: rec.id, feedback: feedback, note: noteText, repo: repo)
            if answered {
                let store = StudyCalibrationStore.shared
                store.noteFeedback(day: rec.day)
                if rec.mode == .adaptive {
                    store.updateAdaptive(sessions: log.sessions, latest: rec)
                }
            }
            TelosHaptics.play(.success)
            onDone()
        }
    }

    private func skip() {
        guard !saving else { return }
        // A note typed before skipping is still kept.
        let noteText = trimmedNote
        if noteText != record.note {
            saving = true
            let rec = record
            let repo = resolvedAppModel(modelRef)?.repo
            Task {
                await StudySessionLog.shared.updateFeedback(id: rec.id, feedback: nil, note: noteText, repo: repo)
                onDone()
            }
        } else {
            onDone()
        }
    }
}

/// One tap-to-answer scale (focus 1–7, sleepiness 1–9) with its two end labels.
@MainActor
private struct LearnScaleQuestion: View {
    let title: LocalizedStringKey
    let range: ClosedRange<Int>
    let lowLabel: LocalizedStringKey
    let highLabel: LocalizedStringKey
    @Binding var selection: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            Text(title)
                .font(TelosType.headline)
                .foregroundStyle(TelosColor.onDarkPrimary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: TelosSpace.xs) {
                ForEach(Array(range), id: \.self) { value in
                    option(value)
                }
            }
            HStack {
                Text(lowLabel)
                Spacer(minLength: TelosSpace.s)
                Text(highLabel)
            }
            .font(TelosType.caption)
            .foregroundStyle(TelosColor.onDarkTertiary)
        }
    }

    private func option(_ value: Int) -> some View {
        let isOn = selection == value
        return Button {
            TelosHaptics.play(.select)
            selection = isOn ? nil : value
        } label: {
            Text(verbatim: "\(value)")
                .font(TelosType.numeralXS)
                .foregroundStyle(isOn ? Color.white : TelosColor.onDarkSecondary)
                .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                .background(RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                    .fill(isOn ? TelosColor.violet : Color.white.opacity(0.08)))
                .contentShape(Rectangle())
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityLabel(Text(verbatim: "\(value)"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

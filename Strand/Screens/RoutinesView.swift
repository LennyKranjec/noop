import SwiftUI
import StrandDesign

// RoutinesView.swift — the fixed points of the day, as the coach plans around them.
//
// Replaces Goals under More. Every field here reaches the coach on every session and every directive
// it writes, as a constraint rather than as background — see `CoachRoutines`.
//
// SAVES AS YOU EDIT. A routine is a handful of times and a line or two, and a Save button on a form
// this short is a button people forget to press and then wonder why the coach still thinks they train
// at six.
//
// BUT NOT PER KEYSTROKE. Each text field keeps its own text and hands it over once the typing pauses
// (`RoutineTextField`), on Return and when it loses focus. Bound straight to `routines`, every letter
// re-rendered the whole form (five date pickers included) and re-encoded and wrote the whole set.

struct RoutinesView: View {
    @State private var routines = CoachRoutines.read()

    var body: some View {
        ScreenScaffold(title: "Routines",
                       subtitle: "Your day's fixed points. The coach plans inside them.",
                       topBackground: liquidScaffoldSky()) {
            StrandCard {
                VStack(alignment: .leading, spacing: 14) {
                    header("THE DAY")
                    TimeRow(label: "Wake up", minutes: $routines.wake, fallback: 6 * 60 + 30)
                    TimeRow(label: "Bedtime", minutes: $routines.bed, fallback: 22 * 60 + 30)
                    TimeRow(label: "Work starts", minutes: $routines.workStart, fallback: 8 * 60)
                    TimeRow(label: "Work ends", minutes: $routines.workEnd, fallback: 17 * 60)
                    TimeRow(label: "Last caffeine", minutes: $routines.caffeineCutoff, fallback: 14 * 60)
                }
            }

            StrandCard {
                VStack(alignment: .leading, spacing: 10) {
                    header("TRAINING")
                    field("e.g. Gym Mon/Wed/Fri 18:00, long run Sunday morning", value: routines.training) { new in
                        update { $0.training = new }
                    }
                    header("MEALS")
                    field("e.g. Breakfast 07:00, lunch 12:30, dinner 19:00", value: routines.meals) { new in
                        update { $0.meals = new }
                    }
                }
            }

            StrandCard {
                VStack(alignment: .leading, spacing: 10) {
                    header("ANYTHING ELSE")
                    Text("School runs, shifts, commutes, a standing appointment — whatever a plan has to fit around.")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(routines.entries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(spacing: 6) {
                                // By id, not by index: a field that commits as its row is removed finds
                                // nothing and writes nothing.
                                field("What", value: entry.title) { new in
                                    update { set in
                                        if let i = set.entries.firstIndex(where: { $0.id == entry.id }) {
                                            set.entries[i].title = new
                                        }
                                    }
                                }
                                field("When / details", value: entry.detail) { new in
                                    update { set in
                                        if let i = set.entries.firstIndex(where: { $0.id == entry.id }) {
                                            set.entries[i].detail = new
                                        }
                                    }
                                }
                            }
                            Button {
                                routines.entries.removeAll { $0.id == entry.id }
                                SystemHaptics.play(.select)
                            } label: {
                                Image(systemName: "trash")
                                    .font(TelosType.glyphRow)
                                    .foregroundStyle(StrandPalette.statusCritical)
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove routine")
                        }
                    }
                    Button {
                        routines.entries.append(CoachRoutineEntry(title: "", detail: ""))
                        SystemHaptics.play(.tap)
                    } label: {
                        Label("Add a routine", systemImage: "plus.circle.fill")
                            .font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            Text("The coach receives all of this at the start of every session, and every quest and "
                 + "briefing it writes is planned inside it.")
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
        .onChangeCompat(of: routines) { CoachRoutines.write($0) }
    }

    private func header(_ text: String) -> some View {
        Text(text)
            .font(StrandFont.overline)
            .tracking(1.2)
            .foregroundStyle(StrandPalette.textSecondary)
    }

    private func field(_ prompt: String, value: String,
                       onCommit: @escaping (String) -> Void) -> some View {
        RoutineTextField(prompt: prompt, value: value, onCommit: onCommit)
    }

    /// Apply a field's committed text and save at once. Written here as well as by the `onChange` above,
    /// because a field also commits as the screen goes away, when that `onChange` may no longer run.
    private func update(_ change: (inout CoachRoutineSet) -> Void) {
        var next = routines
        change(&next)
        guard next != routines else { return }
        routines = next
        CoachRoutines.write(next)
    }
}

/// One routine text field. Holds its own text while it is edited, so a keystroke re-renders this field
/// only, and commits 400 ms after the typing pauses, on Return, on losing focus and on going away.
private struct RoutineTextField: View {
    let prompt: String
    /// The committed text, as the form holds it.
    let value: String
    let onCommit: (String) -> Void

    @State private var local: String
    @State private var commitTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    init(prompt: String, value: String, onCommit: @escaping (String) -> Void) {
        self.prompt = prompt
        self.value = value
        self.onCommit = onCommit
        _local = State(initialValue: value)
    }

    var body: some View {
        TextField(prompt, text: $local, axis: .vertical)
            .font(StrandFont.body)
            .lineLimit(1...4)
            .padding(10)
            .background(StrandPalette.surfaceInset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .focused($focused)
            .onSubmit { commit() }
            .onChangeCompat(of: local) { _ in scheduleCommit() }
            .onChangeCompat(of: focused) { isFocused in
                if !isFocused { commit() }
            }
            // A change from outside the field (never while it is being typed in).
            .onChangeCompat(of: value) { outside in
                if !focused, outside != local { local = outside }
            }
            .onDisappear { commit() }
    }

    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            commit()
        }
    }

    private func commit() {
        commitTask?.cancel()
        guard local != value else { return }
        onCommit(local)
    }
}

/// One optional time of day: a switch that turns it on, and the time once it is.
private struct TimeRow: View {
    let label: String
    @Binding var minutes: Int?
    /// What the picker starts at when the row is switched on.
    let fallback: Int

    private var enabled: Binding<Bool> {
        Binding(get: { minutes != nil }, set: { minutes = $0 ? (minutes ?? fallback) : nil })
    }

    private var date: Binding<Date> {
        Binding(
            get: {
                let m = minutes ?? fallback
                return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            },
            set: {
                let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                minutes = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            })
    }

    var body: some View {
        HStack {
            Toggle(isOn: enabled) {
                Text(label)
                    .font(StrandFont.body)
                    .foregroundStyle(StrandPalette.textPrimary)
            }
            .fixedSize()
            Spacer(minLength: 8)
            if minutes != nil {
                DatePicker("", selection: date, displayedComponents: .hourAndMinute)
                    .labelsHidden()
            }
        }
    }
}

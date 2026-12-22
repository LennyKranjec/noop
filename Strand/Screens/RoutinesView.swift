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

            // THE MORNING'S STEPS (owner, 2026-12): Home's State card shows them as a short timeline while
            // the morning runs, the wake above them.
            StrandCard {
                VStack(alignment: .leading, spacing: 10) {
                    header("MORGEN-ABLAUF")
                    Text("Timed steps after waking, e.g. a light, breakfast, the bathroom. Shown on Home while they run.")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(routines.morning) { item in
                        // By id, as the entries below: a row that commits as it is removed writes nothing.
                        MorningItemRow(
                            item: item,
                            onTitle: { new in updateMorning(item.id) { $0.title = new } },
                            onStart: { new in updateMorning(item.id) { $0.start = new } },
                            onEnd: { new in updateMorning(item.id) { $0.end = new } },
                            onSymbol: { new in updateMorning(item.id) { $0.symbol = new } },
                            onRemove: {
                                routines.morning.removeAll { $0.id == item.id }
                                SystemHaptics.play(.select)
                            })
                    }
                    Button {
                        routines.morning.append(CoachMorningItem(start: nextMorningStart, end: nil, title: "",
                                                                 symbol: "sun.max"))
                        SystemHaptics.play(.tap)
                    } label: {
                        Label("Add a morning step", systemImage: "plus.circle.fill")
                            .font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.accent)
                    }
                    .buttonStyle(.plain)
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

    /// Change one morning step, by id, and save.
    private func updateMorning(_ id: UUID, _ change: (inout CoachMorningItem) -> Void) {
        var next = routines
        guard let i = next.morning.firstIndex(where: { $0.id == id }) else { return }
        change(&next.morning[i])
        guard next != routines else { return }
        routines = next
        CoachRoutines.write(next)
    }

    /// Where a new morning step starts: after the last one, else at the wake time, else at 07:00.
    private var nextMorningStart: Int {
        if let last = routines.morning.max(by: { $0.start < $1.start }) {
            return (last.end ?? last.start + 30) % (24 * 60)
        }
        return routines.wake ?? 7 * 60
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

/// One morning step: its icon (a menu of fixed symbols), its title, its start and an optional end.
private struct MorningItemRow: View {
    let item: CoachMorningItem
    let onTitle: (String) -> Void
    let onStart: (Int) -> Void
    let onEnd: (Int?) -> Void
    let onSymbol: (String) -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Menu {
                    ForEach(CoachMorningItem.symbols, id: \.self) { symbol in
                        Button { onSymbol(symbol) } label: { Label(symbol, systemImage: symbol) }
                    }
                } label: {
                    Image(systemName: item.symbol)
                        .font(TelosType.glyphRow)
                        .foregroundStyle(StrandPalette.accent)
                        .frame(width: 34, height: 34)
                        .background(StrandPalette.surfaceInset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .accessibilityLabel("Icon")
                RoutineTextField(prompt: "What", value: item.title, onCommit: onTitle)
                Button(action: onRemove) {
                    Image(systemName: "trash")
                        .font(TelosType.glyphRow)
                        .foregroundStyle(StrandPalette.statusCritical)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove morning step")
            }
            HStack(spacing: 8) {
                Text("From")
                    .font(StrandFont.footnote)
                    .foregroundStyle(StrandPalette.textSecondary)
                DatePicker("", selection: Self.binding(item.start, set: onStart), displayedComponents: .hourAndMinute)
                    .labelsHidden()
                Spacer(minLength: 8)
                Toggle(isOn: Binding(get: { item.end != nil },
                                     set: { onEnd($0 ? (item.end ?? (item.start + 30) % (24 * 60)) : nil) })) {
                    Text("Until")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textSecondary)
                }
                .fixedSize()
                if let end = item.end {
                    DatePicker("", selection: Self.binding(end, set: { onEnd($0) }), displayedComponents: .hourAndMinute)
                        .labelsHidden()
                }
            }
        }
    }

    /// A clock-time binding over minutes past midnight.
    private static func binding(_ minutes: Int, set: @escaping (Int) -> Void) -> Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
            },
            set: {
                let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                set((c.hour ?? 0) * 60 + (c.minute ?? 0))
            })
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

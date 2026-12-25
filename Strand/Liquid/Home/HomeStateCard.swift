import SwiftUI
import Combine
import StrandDesign
import StrandAnalytics

// HomeStateCard.swift — the STATE card in Today's-mission slot under the vitals strip (owner, 2026-12,
// with missions off: `MissionsFeature`). Which state the day is in now and what comes next, plus the room.
//
//   · Morning — the wearer's own timed morning steps (More → Routines → Morgen-Ablauf), the wake first,
//               the one happening now lit.
//   · Focus   — inside the work window from the routines: "until <work end>".
//   · Day     — the rest of the waking day: when the wind-down starts.
//   · Sleep   — from the wind-down to the wake: wind-down · lights out · wake, the current stage lit. The
//               sleep anchor's plan when there is one (`SleepScheduleProvider`), else the routines' bedtime.
//   · Training — while a workout runs.
//   · The room — temperature · humidity, judged for the window the room is in (`RoomClimatePlan`: focus
//               by day, sleep in the evening), small, under a hairline. Only with a sensor and a reading.
//   · The desk display's readings and their chart (`RoomHistoryTile`), as soon as it has delivered any.
//
// EVERY TIME COMES FROM THE WEARER'S OWN STORES at runtime (routines, sleep plan); none is written here.
// With no routines at all the card says where to set them.
//
// COST: shapes and text; static SF Symbols, no animation. One `TimelineView(.everyMinute)` so the lit step
// follows the clock. Routines are re-read on appearance; the room reading arrives de-duplicated.

// MARK: - What the card shows (pure)

/// One step on the card's short timeline.
struct HomeStateStep: Equatable, Identifiable {
    let id: String
    /// Minutes past midnight.
    let minute: Int
    let title: String
    let symbol: String
}

/// The card at one instant.
struct HomeStateSnapshot: Equatable {
    enum Phase: Equatable { case morning, focus, day, sleep, training, unset }

    let phase: Phase
    /// The state's name.
    let title: String
    /// One short line beside it ("until 17:00", "next: Lights out 22:30"), optional.
    let detail: String?
    /// The morning or sleep steps, in order; empty otherwise.
    let steps: [HomeStateStep]
    /// Index into `steps` of the step happening now (the first one while none has started).
    let currentIndex: Int?
}

/// The sleep times the card needs, in minutes past midnight. From the sleep anchor's plan, or nil.
struct HomeStateSleepTimes: Equatable {
    let windDown: Int
    let lightsOut: Int
    let wake: Int
}

enum HomeStatePlanner {

    /// The fallback length of a morning step without an end, in minutes.
    static let stepMinutes = 30

    static func snapshot(minute rawMinute: Int, routines r: CoachRoutineSet, sleep: HomeStateSleepTimes?,
                         workoutActive: Bool) -> HomeStateSnapshot {
        let m = RoomClimateSchedule.wrap(rawMinute)
        func within(_ x: Int, _ from: Int, _ to: Int) -> Bool { RoomClimateSchedule.within(x, from: from, to: to) }
        func clock(_ minute: Int) -> String { CoachRoutines.clock(minute) }

        // THE SLEEP TIMES: the anchor's plan first, else the routines' bedtime with the plan's wind-down lead.
        let windDown: Int? = sleep?.windDown ?? r.bed.map { RoomClimateSchedule.wrap($0 - SleepAnchor.windDownLeadMin) }
        let lightsOut: Int? = sleep?.lightsOut ?? r.bed
        let wake: Int? = r.wake ?? sleep?.wake

        // THE MORNING STEPS: the wake as a point, then the wearer's own items.
        let items = r.morningItems
        var morning: [HomeStateStep] = []
        if let wake, !items.isEmpty {
            morning.append(HomeStateStep(id: "wake", minute: wake, title: String(localized: "Wake"), symbol: "sunrise"))
        }
        morning += items.map { HomeStateStep(id: $0.id.uuidString, minute: $0.start, title: $0.title, symbol: $0.symbol) }
        let morningStart: Int? = morning.first?.minute
        let morningEnd: Int? = items.map { $0.end ?? ($0.start + HomeStatePlanner.stepMinutes) }.max().map { RoomClimateSchedule.wrap($0) }

        if workoutActive {
            return HomeStateSnapshot(phase: .training, title: String(localized: "Training"), detail: nil,
                                     steps: [], currentIndex: nil)
        }

        // MORNING, while its steps run.
        if let start = morningStart, let end = morningEnd, within(m, start, end) {
            let index = current(morning, minute: m, windowStart: start)
            let next = index.flatMap { $0 + 1 < morning.count ? morning[$0 + 1] : nil }
            return HomeStateSnapshot(
                phase: .morning, title: String(localized: "Morning"),
                detail: next.map { String(localized: "next: \($0.title) \(clock($0.minute))") },
                steps: morning, currentIndex: index)
        }

        // SLEEP, from the wind-down to the wake.
        if let start = windDown, let end = wake ?? morningStart, within(m, start, end) {
            var steps = [HomeStateStep(id: "windDown", minute: start, title: String(localized: "Wind-down"),
                                       symbol: "moon.zzz")]
            if let lightsOut {
                steps.append(HomeStateStep(id: "lightsOut", minute: lightsOut, title: String(localized: "Lights out"),
                                           symbol: "bed.double"))
            }
            steps.append(HomeStateStep(id: "wakeNext", minute: end, title: String(localized: "Wake"), symbol: "sunrise"))
            let index = current(steps, minute: m, windowStart: start)
            let next = index.flatMap { $0 + 1 < steps.count ? steps[$0 + 1] : nil }
            return HomeStateSnapshot(
                phase: .sleep, title: String(localized: "Sleep"),
                detail: next.map { String(localized: "next: \($0.title) \(clock($0.minute))") },
                steps: steps, currentIndex: index)
        }

        // FOCUS, inside the work window.
        if let ws = r.workStart, let we = r.workEnd, within(m, ws, we) {
            return HomeStateSnapshot(phase: .focus, title: String(localized: "Focus"),
                                     detail: String(localized: "until \(clock(we))"), steps: [], currentIndex: nil)
        }

        if r.isEmpty && sleep == nil {
            return HomeStateSnapshot(phase: .unset, title: String(localized: "Day"), detail: nil,
                                     steps: [], currentIndex: nil)
        }

        // THE REST OF THE DAY: what opens next.
        var detail: String?
        if let ws = r.workStart, r.workEnd != nil, let wd = windDown,
           RoomClimateSchedule.wrap(ws - m) < RoomClimateSchedule.wrap(wd - m) {
            detail = String(localized: "Focus from \(clock(ws))")
        } else if let wd = windDown {
            detail = String(localized: "Wind-down from \(clock(wd))")
        } else if let ws = r.workStart {
            detail = String(localized: "Focus from \(clock(ws))")
        }
        return HomeStateSnapshot(phase: .day, title: String(localized: "Day"), detail: detail,
                                 steps: [], currentIndex: nil)
    }

    /// The last step already started, measured round the clock from the window's start; the first step while
    /// none has started.
    static func current(_ steps: [HomeStateStep], minute: Int, windowStart: Int) -> Int? {
        guard !steps.isEmpty else { return nil }
        let now = RoomClimateSchedule.wrap(minute - windowStart)
        var index = 0
        for (i, step) in steps.enumerated() where RoomClimateSchedule.wrap(step.minute - windowStart) <= now {
            index = i
        }
        return index
    }
}

// MARK: - The card

struct HomeStateCard: View {
    let workoutActive: Bool
    /// The room row's tap: the bedroom settings, as the old bedroom tile did.
    let onOpenRoom: () -> Void
    /// The desk display's part: its chart over time.
    let onOpenRoomHistory: () -> Void

    /// Re-read on appearance (the wearer edits them under More → Routines).
    @State private var routines = CoachRoutines.read()
    /// The last room reading, de-duplicated (the sensor's other publishes never re-render the card).
    @State private var room: ClimateReading?

    var body: some View {
        TimelineView(.everyMinute) { timeline in
            card(now: timeline.date)
        }
        .onAppear {
            let fresh = CoachRoutines.read()
            if fresh != routines { routines = fresh }
        }
        .onReceive(BedroomClimate.shared.$latest.removeDuplicates()) { next in
            if next != room { room = next }
        }
    }

    private func sleepTimes(now: Date) -> HomeStateSleepTimes? {
        guard let plan = SleepScheduleProvider.shared.plan(wakingOn: SleepScheduleProvider.comingWakeDate(now: now))
        else { return nil }
        return HomeStateSleepTimes(windDown: plan.windDownStartMin, lightsOut: plan.bedtimeMin, wake: plan.anchorMin)
    }

    private func card(now: Date) -> some View {
        let snap = HomeStatePlanner.snapshot(minute: RoomClimateSchedule.minuteOfDay(now, Calendar.current),
                                             routines: routines, sleep: sleepTimes(now: now),
                                             workoutActive: workoutActive)
        // The display's part brings its own gap, so without a display nothing is left behind.
        return VStack(alignment: .leading, spacing: 0) {
            state(snap, now: now)
            RoomHistoryTile(onOpen: onOpenRoomHistory)
        }
        .padding(.vertical, TelosSpace.m)
        .padding(.horizontal, TelosSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NoopPanelSurface(cornerRadius: TelosRadius.card, elevated: true))
    }

    private func state(_ snap: HomeStateSnapshot, now: Date) -> some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            header(snap)
            if !snap.steps.isEmpty {
                VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                    ForEach(Array(snap.steps.enumerated()), id: \.element.id) { i, step in
                        stepRow(step, state: rowState(i, current: snap.currentIndex))
                    }
                }
            }
            if routines.isEmpty {
                Text("Set your day under More → Routines to see it here.")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let room, BedroomClimate.shared.isConfigured {
                Rectangle()
                    .fill(TelosColor.line)
                    .frame(height: TelosStroke.hair)
                    .accessibilityHidden(true)
                roomRow(room, now: now)
            }
        }
    }

    private func header(_ snap: HomeStateSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
            Image(systemName: Self.symbol(snap.phase))
                .font(TelosType.glyphRow)
                .foregroundStyle(TelosColor.mint)
                .accessibilityHidden(true)
            Text("State")
                .telosScale()
                .textCase(.uppercase)
                .foregroundStyle(TelosColor.textSecondary)
            if snap.phase != .unset {
                Text(verbatim: snap.title)
                    .font(TelosType.subhead.weight(.semibold))
                    .foregroundStyle(TelosColor.textPrimary)
                    .lineLimit(1)
            }
            Spacer(minLength: TelosSpace.s)
            if let detail = snap.detail {
                Text(verbatim: detail)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private enum RowState { case past, now, ahead }

    private func rowState(_ index: Int, current: Int?) -> RowState {
        guard let current else { return .ahead }
        return index < current ? .past : (index == current ? .now : .ahead)
    }

    private func stepRow(_ step: HomeStateStep, state: RowState) -> some View {
        let ink: Color = state == .now ? TelosColor.mint
            : (state == .past ? TelosColor.textTertiary : TelosColor.textSecondary)
        return HStack(spacing: TelosSpace.s) {
            Image(systemName: step.symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(verbatim: CoachRoutines.clock(step.minute))
                .font(TelosType.numeralXS)
            Text(verbatim: step.title)
                .font(state == .now ? TelosType.footnote.weight(.semibold) : TelosType.footnote)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(ink)
        .padding(.vertical, TelosSpace.xxs)
        .padding(.horizontal, TelosSpace.s)
        .background(state == .now ? TelosColor.mint.opacity(0.10) : Color.clear, in: Capsule(style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(state == .now ? .isSelected : [])
    }

    /// The room, judged for the window it is in (focus by day, sleep in the evening). A tap opens its settings.
    private func roomRow(_ r: ClimateReading, now: Date) -> some View {
        let ctx = RoomClimatePlan.context(for: r, now: now)
        let target = Self.num(ctx.targets.temp.lowerBound) + "–" + Self.num(ctx.targets.temp.upperBound) + " °C"
        return Button(action: onOpenRoom) {
            HStack(spacing: TelosSpace.s) {
                Image(systemName: "bed.double")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TelosColor.textTertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(verbatim: String(format: "%.1f °C · %.0f %%", r.temperatureC, r.humidityPct))
                    .font(TelosType.numeralXS)
                    .foregroundStyle(TelosColor.textPrimary)
                Text(verbatim: ctx.mode.label + " " + target)
                    .font(TelosType.caption)
                    .foregroundStyle(ctx.isGood ? TelosColor.textTertiary : TelosColor.warning)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, TelosSpace.s)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Opens the bedroom settings"))
    }

    private static func symbol(_ phase: HomeStateSnapshot.Phase) -> String {
        switch phase {
        case .morning: return "sunrise"
        case .focus: return "brain.head.profile"
        case .day: return "sun.max"
        case .sleep: return "moon.zzz"
        case .training: return "figure.run"
        case .unset: return "clock"
        }
    }

    /// 20 → "20", 22.5 → "22.5".
    private static func num(_ v: Double) -> String {
        v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }
}

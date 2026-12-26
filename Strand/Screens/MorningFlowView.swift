import SwiftUI
import StrandAnalytics
import StrandDesign
import WhoopStore

// MorningFlowView.swift — the first open of the day: the dream, the night in a few taps, the daily brief.
//
// THREE STAGES, ONE SCREEN AT A TIME, in the look of a diagnostic: a segmented progress bar and a step
// counter beside a glass close/back control, a small wide-tracked overline, a heavy wide headline, four
// option cards with an icon, a title, a line of explanation and a radio, and one white CONFIRM at the foot.
//
//   1. The dream, written down before it fades.
//   2. The night, as four-option questions (`DreamQuestions`).
//   3. The daily brief: the level the day starts on; Rest and Charge; the night's key figures against
//      yesterday's; a written brief — light, and how to shape the day; and the gate's checklist.
//   4. Today's weight, skippable.
//   5. The life in weeks: the days left to the average German life expectancy, and one dot per week.
//   6. The day's gear: Steady, Push or Relentless, which sets the day's quest targets
//      (`QuestDifficulty`), with the level still on screen.
//
// THE BRIEF DOES NOT LET GO UNTIL THE NIGHT IS IN. Its continue control is gated on `MorningGate`:
// the strap's backlog drained, the pass that scores the night finished, and today's level actually
// written to the ledger. It says which of those it is waiting for, and after a bounded wait it opens
// with an explicit note that the figures may still move. See `MorningGate.swift`.
//
// THE DAY'S LEVEL IS COMPUTED HERE. Opening the flow marks the day as begun (`LevelDayFreeze.beginDay`),
// forces a fresh sync of strap and cloud, and reloads the level — so by the time the brief is on screen,
// today's level has been scored from the night and written to the ledger. The work starts the moment the
// flow opens, and runs while the wearer is writing, so the brief is ready when they reach it.
//
// IF THE NIGHT IS NOT IN YET, THE BRIEF SAYS SO. It used to show whatever the strip was holding up, which
// before the night landed was yesterday's level under the heading "your level today". Now the brief shows
// a level only once TODAY's entry exists in the ledger, and until then says the night is still syncing —
// and keeps looking, for a while, as syncs come in.
//
// TELOS 2.0 (§6.12): the diagnostic register, dark-only and TOKENISED. Every colour is a
// `TelosColor.diag*` token (signal = the wearer's accent, alarm = `critical`), every face a `TelosType`
// token (`diagnostic` / `diagnosticS` ceremonial, `scale` overlines, `scaleNumber` qualifiers). No
// literal colour or point size lives in this file. Motion: nothing loops; the level counts up only when
// its value CHANGES (`CountUpText`), Rest / Charge rings settle on a new value only (`TelosRing`), the
// progress segments step with `TelosMotion.settle`. Reduce Motion is honoured by those components.

// MARK: - The look

/// The morning flow's surfaces, built from the design-system tokens only (§4.1 diagnostic register).
private enum Diag {
    static let cardRadius: CGFloat = TelosRadius.tile
    /// The card shape every surface in the flow uses.
    static var card: RoundedRectangle { RoundedRectangle(cornerRadius: cardRadius, style: .continuous) }
    /// The primary (CONFIRM / continue) capsule height — a 44 pt target with room for AX sizes.
    static let actionHeight: CGFloat = 56
}

private extension View {
    /// A diagnostic card: `diagCard` fill + 1 pt `diagLine` hairline. No shadow (§4.6 flat).
    func diagCard(stroke: Color = TelosColor.diagLine, lineWidth: CGFloat = TelosStroke.line) -> some View {
        self
            .background(TelosColor.diagCard, in: Diag.card)
            .overlay(Diag.card.strokeBorder(stroke, lineWidth: lineWidth))
    }

    /// Glass role 5 (§4.9): the close / back control on a full-screen cover. iOS 26 Liquid Glass through
    /// the one helper family; everywhere else the solid fallback surface (no material, no blur).
    func morningGlassControl() -> some View {
        self.nativeLiquidGlassButtonChrome(controlSize: .regular) {
            self
                .buttonStyle(TelosPressButtonStyle())
                .nativeLiquidGlassFallbackSurface(Circle())
        }
    }
}

/// The wide-tracked small-caps overline of the register (`scale`, `diagMuted`).
private struct DiagOverline: View {
    let text: Text

    init(_ key: LocalizedStringKey) { self.text = Text(key) }
    init(verbatim: String) { self.text = Text(verbatim: verbatim) }

    var body: some View {
        text
            .telosScale()
            .textCase(.uppercase)
            .foregroundStyle(TelosColor.diagMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The ceremonial primary action: `diagnosticS` on a white capsule (§6.12). Disabled = the same capsule
/// at `disabled` opacity. No glow: one flat capsule, nothing stacked.
private struct DiagPrimaryButton: View {
    let title: LocalizedStringKey
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(TelosType.diagnosticS)
                .tracking(TelosType.Tracking.diagnosticS)
                .textCase(.uppercase)
                .foregroundStyle(TelosColor.diagField)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .frame(minHeight: Diag.actionHeight)
                .background(TelosColor.diagText, in: Capsule(style: .continuous))
                .opacity(enabled ? TelosOpacity.full : TelosOpacity.disabled)
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(TelosPressButtonStyle())
        .disabled(!enabled)
    }
}

/// One cell per step: `diagSignal` (the accent) up to and including the current step, `diagLine`
/// after it, plus the "2/7" counter. The segments step with `settle` when the step changes.
private struct MorningProgress: View {
    let step: Int
    let total: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: TelosSpace.s) {
            HStack(spacing: TelosSpace.xs) {
                ForEach(0..<max(total, 1), id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(index <= step ? TelosColor.diagSignal : TelosColor.diagLine)
                        .frame(height: TelosStroke.rail)
                }
            }
            .animation(TelosMotion.gated(TelosMotion.settle, reduced: reduceMotion), value: step)
            Text("\(min(step + 1, total))/\(total)")
                .font(TelosType.scaleNumber)
                .foregroundStyle(TelosColor.diagMuted)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(min(step + 1, total))/\(total)"))
    }
}

// MARK: - The weigh-in

/// Today's weight, after the brief: a scale, one number to a tenth of a kilo, nudged from the last one.
/// Saving sets the profile weight (calories, VO₂max) and keeps the day's point under its own source.
/// It opens on the newest reading of either source (`Repository.weightByDay`), the profile weight only
/// until that read lands, and names the reading before today with the change against it.
private struct MorningWeightView: View {
    let step: Int
    let total: Int
    let onDone: () -> Void

    @EnvironmentObject private var repo: Repository
    @EnvironmentObject private var profile: ProfileStore
    /// The weight in tenths of a kilo, so a nudge can never leave a rounding error behind.
    @State private var tenths = 0
    @State private var started = false
    /// Set by the first nudge, so the stored reading landing late never overwrites the wearer's number.
    @State private var touched = false
    /// The newest reading before today, for the small comparison line.
    @State private var previous: WeightReading? = nil

    private var kg: Double { Double(tenths) / 10 }

    var body: some View {
        VStack(spacing: 0) {
            MorningProgress(step: step, total: total)
                .padding(.top, TelosSpace.m)
            Spacer(minLength: TelosSpace.l)
            VStack(spacing: TelosSpace.l) {
                Image(systemName: "scalemass.fill")
                    .font(.system(size: 64, weight: .light))
                    .foregroundStyle(TelosColor.diagSignal)
                    .accessibilityHidden(true)
                DiagOverline("Today's weight")
                HStack(alignment: .firstTextBaseline, spacing: TelosSpace.xs) {
                    Text(verbatim: String(format: "%.1f", kg))
                        .font(.system(size: 76, weight: .light, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(TelosColor.diagText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(verbatim: "kg")
                        .font(TelosType.headline)
                        .foregroundStyle(TelosColor.diagMuted)
                }
                .accessibilityElement(children: .combine)
                if let previous {
                    Text(verbatim: comparisonLine(previous))
                        .font(TelosType.caption)
                        .monospacedDigit()
                        .foregroundStyle(TelosColor.diagMuted)
                }
                HStack(spacing: TelosSpace.s) {
                    nudge("−1", -10)
                    // The tenths repeat while held, so a kilo or two is not ten taps.
                    RepeatingWeightNudge(label: "−0.1") { bump(-1) }
                    RepeatingWeightNudge(label: "+0.1") { bump(1) }
                    nudge("+1", 10)
                }
            }
            .frame(maxWidth: .infinity)
            Spacer(minLength: TelosSpace.l)
            DiagPrimaryButton(title: "Save weight", enabled: tenths >= 300) { save() }
            Button { onDone() } label: {
                Text("Skip")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.diagMuted)
                    .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
            }
            .padding(.bottom, TelosSpace.m)
        }
        .padding(.horizontal, TelosSpace.xl)
        .onAppear {
            guard !started else { return }
            started = true
            tenths = Int((profile.weightKg * 10).rounded())
        }
        .task { await loadLatest() }
    }

    /// The newest reading of either source pre-fills the scale; the one before today is the comparison.
    private func loadLatest() async {
        let series = await repo.weightByDay(days: 400)
        let today = Repository.localDayKey(Date())
        previous = WeightReading.before(series, dayKey: today)
        if !touched, let latest = WeightReading.latest(series, onOrBefore: today) {
            tenths = min(2500, max(300, Int((latest.kg * 10).rounded())))
        }
    }

    /// "Yesterday 74.8 kg · +0.2 kg" — or the reading's date when it is older than yesterday.
    private func comparisonLine(_ prior: WeightReading) -> String {
        let yesterday = Repository.localDayKey(Date().addingTimeInterval(-86_400))
        let when = prior.day == yesterday ? String(localized: "Yesterday") : (WeightReading.shortDate(prior.day) ?? prior.day)
        let change = kg - prior.kg
        let sign = abs(change) < 0.05 ? "±" : (change > 0 ? "+" : TelosType.minus)
        return "\(when) " + String(format: "%.1f kg", prior.kg) + " \u{00B7} " + sign + String(format: "%.1f kg", abs(change))
    }

    private func bump(_ delta: Int) {
        touched = true
        TelosHaptics.play(.select)
        tenths = min(2500, max(300, tenths + delta))
    }

    private func nudge(_ label: String, _ delta: Int) -> some View {
        Button {
            bump(delta)
        } label: {
            Text(verbatim: label)
                .font(TelosType.headline)
                .monospacedDigit()
                .foregroundStyle(TelosColor.diagText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                .background(TelosColor.diagLine, in: Capsule(style: .continuous))
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityLabel(Text(verbatim: label + " kg"))
    }

    private func save() {
        let value = kg
        profile.weightKg = value
        let day = Repository.localDayKey(Date())
        Task { await repo.logManualWeight(kg: value, day: day) }
        TelosHaptics.play(.success)
        onDone()
    }
}

/// A ±0.1 nudge that repeats while held: one step on touch-down, then a steady repeat after a short pause.
/// Drawn like the plain nudges; VoiceOver gets one step per activation.
private struct RepeatingWeightNudge: View {
    let label: String
    let action: () -> Void

    @State private var repeater: Task<Void, Never>? = nil

    var body: some View {
        Text(verbatim: label)
            .font(TelosType.headline)
            .monospacedDigit()
            .foregroundStyle(TelosColor.diagText)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
            .background(TelosColor.diagLine, in: Capsule(style: .continuous))
            .opacity(repeater == nil ? 1 : 0.7)
            .contentShape(Capsule(style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in start() }
                    .onEnded { _ in stop() }
            )
            .onDisappear { stop() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label + " kg"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }

    private func start() {
        guard repeater == nil else { return }
        action()
        let fire = action
        repeater = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            while !Task.isCancelled {
                fire()
                try? await Task.sleep(nanoseconds: 90_000_000)
            }
        }
    }

    private func stop() {
        repeater?.cancel()
        repeater = nil
    }
}

// MARK: - Life in weeks

/// The life in weeks (owner, 2026-12), after the weigh-in: the days left to the average life expectancy
/// in Germany (`LifeInWeeks`), counted down from the figure seen last time, and every week of the life as
/// one dot. German copy, as asked. Without a date of birth it says where to enter one and shows no number.
private struct MorningLifeWeeksView: View {
    let step: Int
    let total: Int
    let onDone: () -> Void

    @EnvironmentObject private var profile: ProfileStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Computed once on appear; nil until then, and for good without a date of birth.
    @State private var snapshot: LifeInWeeks.Snapshot? = nil
    /// The remaining-days figure on screen: the one seen last time, then today's.
    @State private var shown = 0
    @State private var started = false
    @State private var countdown: Task<Void, Never>? = nil

    /// Today's figure and its day, so the next morning's count starts where this one ended.
    private static let lastValueKey = "morning.lifeWeeks.lastRemaining"
    private static let lastDayKey = "morning.lifeWeeks.lastDay"
    /// One short count, never looping (the §2.1 settle budget).
    private static let countDuration: Double = TelosMotion.settleBudget
    /// Lets the page swap finish before the count starts.
    private static let countDelayNanos: UInt64 = 350_000_000
    private static let numeralSize: CGFloat = 64
    private static let overline = "DEIN LEBEN IN WOCHEN"
    private static let missingNote = "Trage dein Geburtsdatum unter Einstellungen \u{2192} Profil ein, um deine Lebenswochen zu sehen."

    var body: some View {
        VStack(spacing: 0) {
            MorningProgress(step: step, total: total)
                .padding(.top, TelosSpace.m)
            if let snapshot {
                header(snapshot)
                    .padding(.top, TelosSpace.xl)
                // The grid fills the space left and scrolls inside it when it is taller.
                GeometryReader { geo in
                    ScrollView(.vertical, showsIndicators: false) {
                        LifeWeeksGrid(totalWeeks: snapshot.totalWeeks, weeksLived: snapshot.weeksLived,
                                      currentWeek: snapshot.currentWeekIndex, width: geo.size.width)
                            .equatable()
                    }
                }
                .padding(.top, TelosSpace.l)
            } else {
                Spacer(minLength: TelosSpace.l)
                VStack(spacing: TelosSpace.l) {
                    DiagOverline(verbatim: Self.overline)
                    if !profile.dateOfBirthIsSet {
                        Text(verbatim: Self.missingNote)
                            .font(TelosType.callout)
                            .foregroundStyle(TelosColor.diagMuted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity)
                Spacer(minLength: TelosSpace.l)
            }
            DiagPrimaryButton(title: "Weiter", enabled: true) { onDone() }
                .padding(.top, TelosSpace.l)
                .padding(.bottom, TelosSpace.m)
        }
        .padding(.horizontal, TelosSpace.xl)
        .onAppear { start() }
        .onDisappear { countdown?.cancel() }
    }

    /// The figure, what it is measured against, and the weeks in one line.
    private func header(_ s: LifeInWeeks.Snapshot) -> some View {
        VStack(spacing: TelosSpace.s) {
            DiagOverline(verbatim: Self.overline)
            VStack(spacing: TelosSpace.xs) {
                Text(verbatim: LifeWeeksFormat.integer(shown))
                    .font(TelosType.levelNumeralFont(size: Self.numeralSize))
                    .foregroundStyle(TelosColor.diagText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText(countsDown: true))
                Text(verbatim: "verbleibende Tage \u{00B7} \u{00D8}-Lebenserwartung in Deutschland ("
                     + LifeWeeksFormat.years(s.expectancyYears) + " J.)")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.diagMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Text(verbatim: statsLine(s))
                .font(TelosType.caption)
                .monospacedDigit()
                .foregroundStyle(TelosColor.diagText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, TelosSpace.xs)
        }
        .frame(maxWidth: .infinity)
    }

    /// "1.612 Wochen gelebt · 2.633 Wochen übrig · 38 % deines Lebens".
    private func statsLine(_ s: LifeInWeeks.Snapshot) -> String {
        let percent = Int((s.fractionLived * 100).rounded())
        return LifeWeeksFormat.integer(s.weeksLived) + " Wochen gelebt \u{00B7} "
            + LifeWeeksFormat.integer(s.weeksRemaining) + " Wochen \u{00FC}brig \u{00B7} "
            + String(percent) + " % deines Lebens"
    }

    /// Computes the page once, saves today's figure, and runs the one count from the last-seen figure.
    private func start() {
        guard !started else { return }
        started = true
        guard profile.dateOfBirthIsSet else { return }
        let now = Date()
        let snap = LifeInWeeks.snapshot(birth: profile.dateOfBirth, sex: profile.sex, today: now)
        let target = snap.daysRemaining
        let todayKey = Repository.localDayKey(now)
        let defaults = UserDefaults.standard
        let from = LifeInWeeks.countdownStart(target: target,
                                              lastValue: defaults.object(forKey: Self.lastValueKey) as? Int,
                                              lastDayKey: defaults.string(forKey: Self.lastDayKey),
                                              todayKey: todayKey)
        snapshot = snap
        // Saved as soon as it is on screen, so a quick "Weiter" still counts as seen.
        defaults.set(target, forKey: Self.lastValueKey)
        defaults.set(todayKey, forKey: Self.lastDayKey)
        guard from != target else {
            shown = target
            return
        }
        // Reduce Motion: today's figure at once, the tick still marks the change.
        guard !reduceMotion else {
            shown = target
            TelosHaptics.play(.settle)
            return
        }
        shown = from
        let duration = Self.countDuration
        countdown = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.countDelayNanos)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: duration)) { shown = target }
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            TelosHaptics.play(.settle)
        }
    }
}

/// German number formats for the life-in-weeks page: "29.713", "79,1", "81,35".
private enum LifeWeeksFormat {
    private static let grouped: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        return f
    }()
    private static let decimal: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.numberStyle = .decimal
        f.minimumFractionDigits = 1
        f.maximumFractionDigits = 2
        return f
    }()

    static func integer(_ n: Int) -> String { grouped.string(from: NSNumber(value: n)) ?? String(n) }
    static func years(_ y: Double) -> String { decimal.string(from: NSNumber(value: y)) ?? String(y) }
}

/// Every week of the life as one dot, 52 to a row and one row per year of age, drawn in ONE `Canvas`
/// (thousands of dots, so no view per dot). Lived weeks are the accent, muted; the week in progress is the
/// full accent and a little larger, static; the rest a dim fill. Every tenth year gets a little more
/// space above it and its age at the left. Equatable, so it redraws only when the size or counts change.
private struct LifeWeeksGrid: View, Equatable {
    let totalWeeks: Int
    let weeksLived: Int
    let currentWeek: Int
    let width: CGFloat

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.totalWeeks == rhs.totalWeeks && lhs.weeksLived == rhs.weeksLived
            && lhs.currentWeek == rhs.currentWeek && lhs.width == rhs.width
    }

    private static let columns = LifeInWeeks.weeksPerRow
    /// Room at the left for the decade ages ("10" … "80").
    private static let labelWidth: CGFloat = 20
    /// Dot diameters as shares of the cell pitch.
    private static let dotShare: CGFloat = 0.7
    private static let currentShare: CGFloat = 0.95
    /// The extra space above every tenth row, as a share of the pitch.
    private static let decadeGapShare: CGFloat = 0.8

    private var rows: Int { max(1, (totalWeeks + Self.columns - 1) / Self.columns) }
    private var pitch: CGFloat { max(1, (width - Self.labelWidth) / CGFloat(Self.columns)) }
    private var height: CGFloat { rowTop(rows - 1) + pitch }

    var body: some View {
        let livedColor = TelosColor.diagSignal.opacity(TelosOpacity.disabled)
        let currentColor = TelosColor.diagSignal
        Canvas { ctx, _ in draw(&ctx, lived: livedColor, current: currentColor) }
            .frame(width: max(0, width), height: height)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: accessibilityText))
    }

    private var accessibilityText: String {
        "Du hast " + LifeWeeksFormat.integer(weeksLived) + " von " + LifeWeeksFormat.integer(totalWeeks)
            + " Wochen gelebt"
    }

    /// The top of a row: one pitch per row, plus the extra gap before every tenth year.
    private func rowTop(_ row: Int) -> CGFloat {
        CGFloat(row) * pitch + CGFloat(row / 10) * pitch * Self.decadeGapShare
    }

    /// The square a week's dot of the given share sits in, centred in its cell.
    private func cell(_ index: Int, share: CGFloat) -> CGRect {
        let d = pitch * share
        let x = Self.labelWidth + CGFloat(index % Self.columns) * pitch + (pitch - d) / 2
        let y = rowTop(index / Self.columns) + (pitch - d) / 2
        return CGRect(x: x, y: y, width: d, height: d)
    }

    private func draw(_ ctx: inout GraphicsContext, lived: Color, current: Color) {
        guard totalWeeks > 0, width > Self.labelWidth else { return }
        // Two paths, two fills: the whole grid in a couple of draw calls.
        var livedPath = Path()
        var restPath = Path()
        for index in 0..<totalWeeks where index != currentWeek {
            let rect = cell(index, share: Self.dotShare)
            if index < weeksLived { livedPath.addEllipse(in: rect) } else { restPath.addEllipse(in: rect) }
        }
        ctx.fill(restPath, with: .color(TelosColor.diagLine))
        ctx.fill(livedPath, with: .color(lived))
        if currentWeek >= 0, currentWeek < totalWeeks {
            ctx.fill(Path(ellipseIn: cell(currentWeek, share: Self.currentShare)), with: .color(current))
        }
        for age in stride(from: 10, to: rows, by: 10) {
            ctx.draw(Text(verbatim: String(age)).font(TelosType.scaleNumber).foregroundColor(TelosColor.diagMuted),
                     at: CGPoint(x: Self.labelWidth - TelosSpace.xs, y: rowTop(age) + pitch / 2), anchor: .trailing)
        }
    }
}

// MARK: - The flow

struct MorningFlowView: View {
    @ObservedObject var levelBar: LevelBarModel
    /// When the flow was put up. The day it begins is the day of THIS moment, not of whenever the view's
    /// task gets to run — a flow presented at 23:59 must not begin tomorrow.
    var presentedAt: Date = Date()
    let onDone: () -> Void

    @EnvironmentObject private var repo: Repository
    /// NOT observed: the coach publishes on every streamed chunk, and this view only calls it from
    /// actions. Observing it re-rendered the whole view per chunk while any generation ran.
    @Environment(\.coachEngine) private var coachRef
    private var coach: AICoachEngine { requireCoach(coachRef) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var brief = DailyBriefModel()
    @State private var step = 0
    @State private var dream = ""
    @State private var answers: [String: Int] = [:]
    @State private var selection: Int?

    private var questions: [DreamQuestion] { DreamQuestions.all }
    /// Dream, questions, brief, the weigh-in, life in weeks, the day's gear.
    private var total: Int { questions.count + 5 }
    private var briefStep: Int { total - 4 }
    /// The morning weigh-in (owner, 2026-12): right after the brief, one number, skippable.
    private var weightStep: Int { total - 3 }
    /// Life in weeks (owner, 2026-12): after the weigh-in, before the gear.
    private var lifeStep: Int { total - 2 }
    private var isBrief: Bool { step == briefStep }
    /// The last page: the three gears. NOT where the flow ends by itself — `onDone` runs when one is
    /// picked, so the day always leaves here with a gear set or with the wearer having said "not today".
    private var isChoice: Bool { step == total - 1 }

    /// The page swap (`screen` token; a plain fade under Reduce Motion).
    private var pageAnimation: Animation {
        reduceMotion ? TelosMotion.fade : TelosMotion.screen
    }

    var body: some View {
        ZStack {
            TelosColor.diagField.ignoresSafeArea()
            if isChoice {
                DifficultyChoiceView(brief: brief, presentedAt: presentedAt, onDone: onDone,
                                     step: step, total: total)
                    .transition(.opacity)
            } else if isBrief {
                DailyBriefView(model: brief, levelBar: levelBar, presentedAt: presentedAt,
                               step: step, total: total) {
                    withAnimation(pageAnimation) { step = weightStep }
                }
                .transition(.opacity)
            } else if step == weightStep {
                MorningWeightView(step: step, total: total) {
                    withAnimation(pageAnimation) { step = lifeStep }
                }
                .transition(.opacity)
            } else if step == lifeStep {
                MorningLifeWeeksView(step: step, total: total) {
                    // Missions off (`MissionsFeature`): no gear page, the flow ends here.
                    if MissionsFeature.enabled {
                        withAnimation(pageAnimation) { step = total - 1 }
                    } else {
                        onDone()
                    }
                }
                .transition(.opacity)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    topBar
                        .padding(.top, TelosSpace.s)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if step == 0 { dreamStage } else { questionStage(questions[step - 1]) }
                        }
                        .padding(.top, TelosSpace.xxl)
                    }
                    confirmButton
                        .padding(.bottom, TelosSpace.m)
                }
                .padding(.horizontal, TelosSpace.xl)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            // The day begins now: today's level from here on, and the work that scores it starts at once.
            LevelDayFreeze.beginDay(now: presentedAt)
            // Put up a second time today (see `LevelDayFreeze.morningFlowOwed`): what was written is still there.
            if dream.isEmpty, answers.isEmpty,
               let saved = DreamJournalStore.shared.entry(day: Repository.localDayKey(presentedAt)) {
                dream = saved.text
                answers = saved.answers
            }
            // A SYNC IS ASKED FOR, NOT MERELY WAITED ON. The last page will not hand the day over until
            // an offload has COMPLETED since this moment (`MorningGate`), and the periodic floor is
            // fifteen minutes wide — so the flow requests one itself, through the same rate-limited
            // `.foreground` entry the app uses on every resume: floored at 90 s, unable to double-start,
            // and a no-op when no strap is bonded.
            resolvedAppModel(nil)?.ble.requestSync(.foreground)
            await brief.prepare(repo: repo, levelBar: levelBar, presentedAt: presentedAt)
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: TelosSpace.m) {
            Button {
                TelosHaptics.play(.tap)
                if step == 0 {
                    // Skipping the morning goes straight to the brief rather than out of it.
                    finishEntry()
                } else {
                    withAnimation(pageAnimation) {
                        step -= 1
                        selection = step == 0 ? nil : answers[questions[step - 1].id]
                    }
                }
            } label: {
                Image(systemName: step == 0 ? "xmark" : "chevron.left")
                    .font(TelosType.glyphControl)
                    .foregroundStyle(TelosColor.diagText)
                    .frame(width: TelosSpace.hitTarget, height: TelosSpace.hitTarget)
                    .contentShape(Circle())
            }
            .morningGlassControl()
            .accessibilityLabel(step == 0 ? "Skip to the brief" : "Back")
            MorningProgress(step: step, total: total)
        }
    }

    // MARK: Stage 1 — the dream

    private var dreamStage: some View {
        VStack(alignment: .leading, spacing: 0) {
            DiagOverline("DREAM JOURNAL")
            Text("What did you dream?")
                .font(TelosType.diagnostic)
                .tracking(TelosType.Tracking.diagnostic)
                .foregroundStyle(TelosColor.diagText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, TelosSpace.m)
            ZStack(alignment: .topLeading) {
                if dream.isEmpty {
                    Text("Write it down before it fades. A few words are enough.")
                        .font(TelosType.callout)
                        .foregroundStyle(TelosColor.diagMuted)
                        .padding(TelosSpace.l)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $dream)
                    .font(TelosType.callout)
                    .foregroundStyle(TelosColor.diagText)
                    .scrollContentBackground(.hidden)
                    .padding(TelosSpace.m)
                    .frame(minHeight: 220)
            }
            .diagCard()
            .padding(.top, TelosSpace.xxl)
        }
    }

    // MARK: Stage 2 — the night

    private func questionStage(_ q: DreamQuestion) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            DiagOverline(verbatim: q.overline)
            Text(q.title)
                .font(TelosType.diagnostic)
                .tracking(TelosType.Tracking.diagnostic)
                .foregroundStyle(TelosColor.diagText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, TelosSpace.m)
            VStack(spacing: TelosSpace.m) {
                ForEach(Array(q.options.enumerated()), id: \.offset) { index, option in
                    OptionCard(option: option, selected: selection == index) {
                        TelosHaptics.play(.select)
                        withAnimation(TelosMotion.gated(TelosMotion.select, reduced: reduceMotion)) {
                            selection = index
                        }
                    }
                }
            }
            .padding(.top, TelosSpace.xxl)
        }
    }

    // MARK: Confirm

    private var confirmEnabled: Bool { step == 0 || selection != nil }

    private var confirmButton: some View {
        DiagPrimaryButton(title: "CONFIRM", enabled: confirmEnabled) {
            guard confirmEnabled else { return }
            TelosHaptics.play(.commit)
            if step > 0, let selection { answers[questions[step - 1].id] = selection }
            if step >= questions.count {
                finishEntry()
            } else {
                withAnimation(pageAnimation) {
                    step += 1
                    selection = answers[questions[step - 1].id]
                }
            }
        }
        .padding(.top, TelosSpace.l)
    }

    /// Save the morning's entry (whatever of it was given) and move on to the brief.
    private func finishEntry() {
        let entry = DreamEntry(day: Repository.localDayKey(Date()), text: dream, answers: answers,
                               updatedAt: Date())
        let hasSomething = !dream.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !answers.isEmpty
        withAnimation(pageAnimation) { step = briefStep }
        Task {
            if hasSomething { await DreamJournalStore.shared.save(entry, repo: repo) }
            await brief.writeSummary(coach: coach, repo: repo, levelBar: levelBar,
                                     dream: hasSomething ? entry : nil)
        }
    }
}

/// The radio of an option / gear card: a 1.5 pt ring, and when selected a 2 pt accent ring with a
/// filled accent dot (§6.12 "accent radio").
private struct DiagRadio: View {
    let selected: Bool

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(selected ? TelosColor.diagSignal : TelosColor.diagMuted,
                              lineWidth: selected ? TelosStroke.data : TelosStroke.strong)
                .frame(width: 28, height: 28)
            if selected {
                Circle().fill(TelosColor.diagSignal).frame(width: 14, height: 14)
            }
        }
        .accessibilityHidden(true)
    }
}

/// One of the four answers: icon, title, line of explanation, radio.
private struct OptionCard: View {
    let option: DreamQuestion.Option
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TelosSpace.l) {
                Image(systemName: option.symbol)
                    .font(TelosType.title2)
                    .foregroundStyle(selected ? TelosColor.diagSignal : TelosColor.diagMuted)
                    .frame(width: 36)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: TelosSpace.xs) {
                    Text(option.title)
                        .font(TelosType.diagnosticS)
                        .foregroundStyle(TelosColor.diagText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(option.subtitle)
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.diagMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: TelosSpace.s)
                DiagRadio(selected: selected)
            }
            .padding(TelosSpace.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .diagCard(stroke: selected ? TelosColor.diagSignal : TelosColor.diagLine,
                      lineWidth: selected ? TelosStroke.data : TelosStroke.line)
            .contentShape(Rectangle())
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - The brief's figures

@MainActor
final class DailyBriefModel: ObservableObject {

    /// One key figure of the night, today against yesterday.
    struct Metric: Identifiable {
        let id: String
        let label: String
        let value: String
        /// Positive when today is higher than yesterday.
        let change: Double?
        /// Whether a rise is good news (HRV) or bad (resting HR).
        let higherIsBetter: Bool?
    }

    @Published private(set) var ready = false
    @Published private(set) var level: Double?
    @Published private(set) var levelYesterday: Double?
    /// How much of the level's formula had data behind it, as whole per cent (nil with no level). Shown
    /// beside the level when below 100, so a partial level never reads like a full one.
    @Published private(set) var coveragePercent: Int?
    /// Today is settled with NO level: its night was never recorded. Not the same as still syncing.
    @Published private(set) var noNight = false
    @Published private(set) var charge: Double?
    @Published private(set) var rest: Double?
    @Published private(set) var metrics: [Metric] = []
    @Published private(set) var summary: String?
    @Published private(set) var writing = false
    @Published private(set) var summaryUnavailable = false
    /// Learn's study guideline for today, nil for a wearer who has never used Learn. See `studyCard`.
    @Published private(set) var studyHours: StudyBudget?
    /// Sundays only: this week against last (`WeeklyDigestSource`, Monday-anchored), for the week-in-review
    /// card. Built once in `prepare`, nil on every other day and with no reading this week.
    @Published private(set) var weekReview: WeeklyDigest?

    private var prepared = false

    /// How long the brief keeps looking for today's level after it is first drawn, and how often.
    static let pollSeconds: UInt64 = 15
    static let pollWindowSeconds = 600
    /// The most the poll is ever extended to reach the night's wake + settle (see `keepPolling`).
    static let pollWindowMaxSeconds = 90 * 60

    /// Whether the brief keeps looking after `waited` seconds: for its ten minutes, and BEYOND them until
    /// just past the level day's wake + settle, when the night counts as over and the day becomes
    /// writable — a brief opened right after waking would otherwise stop looking twenty minutes before
    /// its own level could be written. Never past `pollWindowMaxSeconds`. Pure.
    nonisolated static func keepPolling(waited: Int, now: Date, wakeSettledAt: Date?) -> Bool {
        if waited < pollWindowSeconds { return true }
        guard waited < pollWindowMaxSeconds, let settled = wakeSettledAt else { return false }
        return now < settled.addingTimeInterval(2 * TimeInterval(pollSeconds))
    }

    /// Sync, score and freeze the day's level, and gather the night's figures.
    func prepare(repo: Repository, levelBar: LevelBarModel, presentedAt: Date = Date()) async {
        guard !prepared else { return }
        prepared = true
        await repo.refreshEverything(force: true)
        await levelBar.reload(repo: repo)
        readLevel(presentedAt: presentedAt)
        await gatherNight(repo: repo)
        weekReview = Self.sundayReview(days: repo.days, presentedAt: presentedAt)
        ready = true

        // THE NIGHT MAY STILL BE ON ITS WAY. Rather than settle for "still syncing", the brief keeps
        // looking for ten minutes — longer when the night's wake + settle is still ahead (`keepPolling`):
        // the ledger is read again every poll (the strip's own retries may have written the day meanwhile), every new sync reloads the level, and every other minute it reloads
        // anyway, in case the deadline has passed and the day has been written as it stands.
        var seq = repo.refreshSeq
        var waited = 0
        while level == nil, !noNight,
              Self.keepPolling(waited: waited, now: Date(), wakeSettledAt: levelBar.levelDayWakeSettledAt) {
            try? await Task.sleep(nanoseconds: Self.pollSeconds * 1_000_000_000)
            if Task.isCancelled { return }
            waited += Int(Self.pollSeconds)
            readLevel(presentedAt: presentedAt)
            if level == nil, repo.refreshSeq != seq || waited % 120 == 0 {
                seq = repo.refreshSeq
                await levelBar.reload(repo: repo)
                readLevel(presentedAt: presentedAt)
            }
            if level != nil { await gatherNight(repo: repo) }
        }
    }

    /// Today's level and yesterday's, from the ledger only. Nil until TODAY is written — the last written
    /// day is never passed off as this morning's, and neither is the level day when it is not today (a
    /// flow whose day did not begin, before 04:00, leaves the level day on yesterday).
    private func readLevel(presentedAt: Date) {
        let calendar = Calendar.current
        let dayKey = LevelWiring.key(from: LevelDayFreeze.levelDay(calendar: calendar), calendar: calendar)
        let ledger = LevelLedger.shared
        let isToday = dayKey == LevelWiring.key(from: presentedAt, calendar: calendar)
        guard isToday, let entry = ledger.entry(dayKey) else {
            level = nil
            levelYesterday = nil
            coveragePercent = nil
            // SETTLED WITH NO ENTRY is a night that was never recorded — no amount of waiting brings it.
            noNight = isToday && ledger.isSettled(dayKey)
            return
        }
        noNight = false
        level = entry.level
        coveragePercent = Int((min(max(entry.coverage, 0), 1) * 100).rounded())
        levelYesterday = LevelWiring.shift(dayKey, -1, calendar).flatMap { LevelLedger.shared.entry($0)?.level }
    }

    /// Rest, Charge and the night's key figures against the night before.
    private func gatherNight(repo: Repository) async {
        let today = Repository.localDayKey(Date())
        let own = await repo.noopScores(day: today)
        let row = repo.days.first { $0.day == today }
        // WHOOP's own night first, as everywhere else: it may have held the strap overnight.
        charge = await repo.whoopCloudDay(today)?.recovery ?? own.charge ?? row?.recovery
        rest = await repo.whoopCloudSleepScore(day: today) ?? own.rest
        studyHours = Self.studyBudget(repo: repo, today: today, charge: charge)

        let yesterdayKey = Repository.localDayKey(Date().addingTimeInterval(-86_400))
        let prev = repo.days.first { $0.day == yesterdayKey }
        metrics = Self.metrics(today: row, yesterday: prev)
    }

    /// Learn's guideline for today from last night's sleep, the week's sleep and Charge — no Effort yet in
    /// the morning, nothing studied yet. Folds any finished study days into the capacity first. Nil when the
    /// wearer has never used Learn.
    private static func studyBudget(repo: Repository, today: String, charge: Double?) -> StudyBudget? {
        // Learn is hidden: no study read, no recalibration, no card.
        guard LearnFeature.enabled else { return nil }
        let log = StudySessionLog.shared
        guard !log.sessions.isEmpty else { return nil }
        let store = StudyCalibrationStore.shared
        store.recalibrate(sessions: log.sessions, today: today)
        let fromKey = Repository.localDayKey(Date().addingTimeInterval(-6 * 86_400))
        let sleep = LearnDayContextLoader.sleepFigures(days: repo.days, today: repo.today, fromKey: fromKey,
                                                       toKey: today)
        let context = StudyDayContext(sleepLastNightHours: sleep.last, sleepMean7Hours: sleep.mean7,
                                      charge: charge, effortToday: nil, studiedTodayMinutes: 0)
        return store.budget(context: context)
    }

    /// The week in review on a Sunday (local calendar), from the merged history already in memory. Nil on
    /// any other day, and for a week with no reading.
    nonisolated static func sundayReview(days: [DailyMetric], presentedAt: Date,
                                         calendar: Calendar = .current) -> WeeklyDigest? {
        guard calendar.component(.weekday, from: presentedAt) == 1 else { return nil }
        let digest = WeeklyDigestSource.digest(from: days, anchorDay: Repository.localDayKey(presentedAt))
        return digest.isEmpty ? nil : digest
    }

    /// The metric that moved most against last week (on its typical spread), both weeks measured. Pure.
    nonisolated static func biggestMover(_ digest: WeeklyDigest) -> WeeklyMetricSummary? {
        digest.metrics
            .filter { $0.weekOverWeek.current.n > 0 && $0.weekOverWeek.previous.n > 0 && $0.normalisedMove != 0 }
            .max { abs($0.normalisedMove) < abs($1.normalisedMove) }
    }

    /// One line for the week ahead, read off the week's balance and the metric that slipped most. Pure.
    nonisolated static func weekFocus(_ digest: WeeklyDigest) -> String {
        switch digest.balance {
        case .overreaching:
            return "Effort outran Charge: put the hard days after a good night, and keep the first two easy."
        case .underloaded:
            return "Charge went unspent: there is room for one or two harder sessions this week."
        case .balanced, .insufficient:
            break
        }
        let slipped = digest.metrics
            .filter { $0.wowGoodness < 0 && !$0.isRoughComparison && $0.metric != .effort }
            .max { abs($0.normalisedMove) < abs($1.normalisedMove) }
        switch slipped?.metric {
        case .rest?: return "Rest slipped: make the sleep window the fixed point of the week."
        case .hrv?, .rhr?: return "Your nightly signals drifted: keep the load moderate until they settle."
        case .charge?: return "Charge dipped: match each day's Effort to the morning's Charge."
        default: return "Keep the rhythm: a steady sleep window and load matched to Charge."
        }
    }

    static func metrics(today: DailyMetric?, yesterday: DailyMetric?) -> [Metric] {
        func m(_ id: String, _ label: String, _ now: Double?, _ then: Double?, _ fmt: (Double) -> String,
               _ higherIsBetter: Bool?) -> Metric? {
            guard let now else { return nil }
            return Metric(id: id, label: label, value: fmt(now), change: then.map { now - $0 },
                          higherIsBetter: higherIsBetter)
        }
        func hm(_ min: Double) -> String { "\(Int(min) / 60)h \(String(format: "%02d", Int(min) % 60))m" }
        let restorative: (DailyMetric?) -> Double? = { d in
            guard let deep = d?.deepMin, let rem = d?.remMin else { return nil }
            return deep + rem
        }
        return [
            m("hrv", "HRV", today?.avgHrv, yesterday?.avgHrv, { "\(Int($0.rounded())) ms" }, true),
            m("rhr", "Resting HR", today?.restingHr.map(Double.init), yesterday?.restingHr.map(Double.init),
              { "\(Int($0.rounded())) bpm" }, false),
            m("sleep", "Sleep", today?.totalSleepMin, yesterday?.totalSleepMin, hm, true),
            m("restorative", "Deep + REM", restorative(today), restorative(yesterday), hm, true),
            m("resp", "Resp. rate", today?.respRateBpm, yesterday?.respRateBpm,
              { String(format: "%.1f /min", $0) }, false),
            m("spo2", "SpO₂", today?.spo2Pct, yesterday?.spo2Pct, { String(format: "%.0f %%", $0) }, true),
            // Deviation only: imports write an absolute wrist °C into this column, not a "+33.1 °C" change.
            m("skin", "Skin temp",
              today?.skinTempDevC.flatMap { VitalBands.isAbsoluteSkinTemp($0) ? nil : $0 },
              yesterday?.skinTempDevC.flatMap { VitalBands.isAbsoluteSkinTemp($0) ? nil : $0 },
              { String(format: "%+.1f °C", $0) }, nil),
        ].compactMap { $0 }
    }

    /// The written brief: the morning briefing, grounded in the night, the level and the morning's answers.
    func writeSummary(coach: AICoachEngine, repo: Repository, levelBar: LevelBarModel, dream: DreamEntry?) async {
        guard summary == nil, !writing else { return }
        writing = true
        defer { writing = false }
        // The figures it is grounded in have to be in first.
        while !ready { try? await Task.sleep(nanoseconds: 200_000_000) }
        var extra: [String] = []
        if let level {
            extra.append(String(format: "Today's level: %.0f (50 = their own average)", level))
        } else if noNight {
            extra.append("No level for today: last night wasn't recorded.")
        } else {
            extra.append("Today's level is not set yet: last night is still syncing.")
        }
        for metric in metrics {
            var line = "\(metric.label): \(metric.value)"
            if let c = metric.change { line += String(format: " (%+.1f vs yesterday)", c) }
            extra.append(line)
        }
        if let dream {
            extra += DreamJournalStore.summary(dream)
            if !dream.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                extra.append("They wrote down a dream this morning.")
            }
        }
        let grounding = RitualGrounding(recovery: charge, sleepScore: rest, strain: nil, extra: extra)
        if let result = await DayRitualScheduler.runIfDue(.morning, repo: repo, coach: coach, grounding: grounding) {
            summary = result.text
        } else {
            summaryUnavailable = true
        }
    }
}

// MARK: - The brief

struct DailyBriefView: View {
    @ObservedObject var model: DailyBriefModel
    @ObservedObject var levelBar: LevelBarModel
    /// When the flow opened — the moment its forced sync started. The gate's freshness test is anchored
    /// to it, not to when this page appeared. See `MorningGateInputs.flowOpenedAt`.
    var presentedAt: Date = Date()
    /// Where this page sits in the flow, for the progress strip.
    var step: Int = 0
    var total: Int = 1
    let onDone: () -> Void

    /// THE GATE. The brief is the last page of figures, and it does not hand the day over until the
    /// night behind those figures is actually in. See `MorningGate.swift`.
    @StateObject private var gate = MorningGateModel()

    var body: some View {
        VStack(spacing: 0) {
            MorningProgress(step: step, total: total)
                .padding(.horizontal, TelosSpace.xl)
                .padding(.top, TelosSpace.m)
            ScrollView {
                VStack(alignment: .leading, spacing: TelosSpace.l) {
                    DiagOverline(verbatim: "DAILY BRIEF · "
                                 + Date().formatted(.dateTime.weekday(.wide).day().month(.wide)))
                        .padding(.top, TelosSpace.l)
                    levelBlock
                    HStack(spacing: TelosSpace.m) {
                        scoreCard("REST", model.rest, TelosColor.rest)
                        scoreCard("CHARGE", model.charge, TelosColor.charge)
                    }
                    // The wearer's own word on their energy, matched later to the first balance Today
                    // computes (`EnergyCheckInStore.attach`). Renders nothing once answered today.
                    EnergyCheckInPrompt(slot: .morning, question: "How much energy do you have this morning?")
                    if !model.metrics.isEmpty { metricsGrid }
                    summaryCard
                    // Sundays only: the week against the one before (`DailyBriefModel.weekReview`).
                    if let week = model.weekReview { weekReviewCard(week) }
                    if LearnFeature.enabled, let study = model.studyHours { studyCard(study) }
                    daylightCard
                }
                .padding(.horizontal, TelosSpace.xl)
                .padding(.bottom, TelosSpace.l)
            }
            VStack(spacing: TelosSpace.m) {
                if gate.stage != .ready || !gate.inputs.levelResolved { gateBlock }
                continueButton
            }
            .padding(.horizontal, TelosSpace.xl)
            .padding(.bottom, TelosSpace.m)
        }
        // The gate asks the brief whether today's level is resolved on every tick: the brief's own poll
        // is what resolves it, and it can land while the gate is waiting. `noNight` counts as resolved —
        // "last night wasn't recorded" is an answer, and no amount of waiting improves it.
        .task {
            await gate.start(flowOpenedAt: presentedAt,
                             levelDueAt: { [levelBar] in levelBar.levelDayWakeSettledAt }) { [model] in
                model.level != nil || model.noNight
            }
        }
    }

    /// WHAT IS HAPPENING AND WHY, while the wearer waits. Named states, the real failure when there is
    /// one, and the only honest progress the protocol offers — a chunk count, never a percentage, because
    /// the strap never says how much it is holding. Under it, the gate's three conditions as a checklist
    /// (pending ○ / done ●), read from the same inputs the gate decides on.
    private var gateBlock: some View {
        let timedOut = gate.stage == .timedOut
        let inputs = gate.inputs
        return VStack(alignment: .leading, spacing: TelosSpace.m) {
            HStack(alignment: .top, spacing: TelosSpace.m) {
                if gate.stage == .ready {
                    // Through ahead of the level, which follows at a known time: a clock, not a spinner.
                    Image(systemName: "clock")
                        .font(TelosType.headline)
                        .foregroundStyle(TelosColor.diagSignal)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                } else if timedOut {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(TelosType.headline)
                        .foregroundStyle(TelosColor.warning)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                } else {
                    ProgressView().tint(TelosColor.diagText).frame(width: 24)
                }
                VStack(alignment: .leading, spacing: TelosSpace.xs) {
                    Text(gate.headline)
                        .telosScale()
                        .foregroundStyle(timedOut ? TelosColor.warning : TelosColor.diagMuted)
                    Text(gate.detail)
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.diagText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: TelosSpace.xs) {
                gateRow("Strap drained", done: !MorningGate.syncOutstanding(inputs))
                gateRow("Night scored", done: !MorningGate.analysisOutstanding(inputs))
                gateRow("Level written", done: inputs.levelResolved)
            }
            .padding(.leading, 24 + TelosSpace.m)
        }
        .padding(TelosSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagCard(stroke: timedOut ? TelosColor.warning : TelosColor.diagLine)
        .accessibilityElement(children: .combine)
    }

    /// One gate condition: ○ while pending, ● once met. The word carries the state too (never colour alone).
    private func gateRow(_ title: LocalizedStringKey, done: Bool) -> some View {
        HStack(spacing: TelosSpace.s) {
            Image(systemName: done ? "circle.fill" : "circle")
                .font(TelosType.caption)
                .foregroundStyle(done ? TelosColor.diagSignal : TelosColor.diagMuted)
                .accessibilityHidden(true)
            Text(title)
                .font(TelosType.scaleNumber)
                .textCase(.uppercase)
                .foregroundStyle(done ? TelosColor.diagText : TelosColor.diagMuted)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? Text("Done") : Text("Pending"))
    }

    /// CONTINUE ANYWAY IS NOT THE SAME BUTTON. A gate that ran out says so on the button itself, so the
    /// wearer who goes on knows they are going on early rather than being told everything was fine.
    private var continueButton: some View {
        let enabled = gate.stage.allowsContinue
        let title: LocalizedStringKey = gate.stage == .timedOut
            ? "CONTINUE ANYWAY" : (MissionsFeature.enabled ? "SET TODAY'S GEAR" : "CONTINUE")
        return DiagPrimaryButton(title: title,
                                 enabled: enabled) {
            guard enabled else { return }
            TelosHaptics.play(.commit)
            onDone()
        }
        .accessibilityHint(Text(enabled ? "" : gate.detail))
    }

    private var levelBlock: some View {
        VStack(alignment: .leading, spacing: TelosSpace.xs) {
            DiagOverline("YOUR LEVEL TODAY")
            if let level = model.level {
                HStack(alignment: .firstTextBaseline, spacing: TelosSpace.m) {
                    // Counts up only when the value CHANGES (a poll that lands a later figure), never on
                    // appear — one `Animatable` numeral, no dispatch loop. Unbounded: no clamp.
                    CountUpText(value: level,
                                format: { "\(Int($0.rounded()))" },
                                font: TelosType.hero,
                                color: TelosColor.diagText,
                                animation: TelosMotion.countUp)
                    if let y = model.levelYesterday {
                        trendLabel(level - y, higherIsBetter: true, suffix: " vs yesterday")
                    }
                }
                // A level built from part of the formula must not read like one built from all of it.
                if let pct = model.coveragePercent, pct < 100 {
                    Text("\(pct)% measured")
                        .font(TelosType.scaleNumber)
                        .textCase(.uppercase)
                        .foregroundStyle(TelosColor.diagMuted)
                }
            } else {
                Text(model.ready ? TelosType.absent : "…")
                    .font(TelosType.hero)
                    .foregroundStyle(TelosColor.diagMuted)
                Text(model.noNight ? "No level for today: last night wasn't recorded."
                     : model.ready ? "Last night is still syncing. Today's level is set once it lands."
                     : "Scoring the night…")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.diagMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Rest / Charge as a thin luminous ring (`TelosRing`): the arc settles on a NEW value only; an
    /// absent score is a dashed bare track with "—", never an empty-looking 0.
    private func scoreCard(_ title: LocalizedStringKey, _ value: Double?, _ tint: Color) -> some View {
        HStack(spacing: TelosSpace.m) {
            TelosRing(value: value, scale: 100, color: tint, diameter: 56, unit: "%",
                      accessibilityLabel: Text(title))
            VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                Text(title)
                    .telosScale()
                    .foregroundStyle(TelosColor.diagMuted)
                if value == nil {
                    Text("Not enough data yet")
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.diagMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(TelosSpace.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagCard()
    }

    private var metricsGrid: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.metrics.enumerated()), id: \.element.id) { index, metric in
                HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
                    Text(metric.label)
                        .font(TelosType.scaleNumber)
                        .textCase(.uppercase)
                        .foregroundStyle(TelosColor.diagMuted)
                    Spacer(minLength: TelosSpace.s)
                    Text(metric.value)
                        .font(TelosType.numeralS)
                        .foregroundStyle(TelosColor.diagText)
                    Group {
                        if let change = metric.change {
                            trendLabel(change, higherIsBetter: metric.higherIsBetter, suffix: "")
                        } else {
                            // No yesterday to compare with: a dash, not a zero change.
                            Text(TelosType.absent)
                                .font(TelosType.numeralXS)
                                .foregroundStyle(TelosColor.diagMuted)
                        }
                    }
                    .frame(minWidth: 64, alignment: .trailing)
                }
                .padding(.vertical, TelosSpace.m)
                .accessibilityElement(children: .combine)
                if index < model.metrics.count - 1 {
                    Rectangle().fill(TelosColor.diagLine).frame(height: TelosStroke.line)
                }
            }
        }
        .padding(.horizontal, TelosSpace.l)
        .diagCard()
    }

    /// An arrow and the SIGNED change (true minus), green when it is good news and amber when it is not.
    /// Flat reads "±0" so it stays distinguishable from "no comparison" ("—").
    private func trendLabel(_ change: Double, higherIsBetter: Bool?, suffix: String) -> some View {
        let flat = abs(change) < 0.05
        let good: Bool? = flat ? nil : higherIsBetter.map { $0 == (change > 0) }
        let tint: Color
        switch good {
        case .some(true): tint = TelosColor.positive
        case .some(false): tint = TelosColor.warning
        case .none: tint = TelosColor.diagMuted
        }
        let magnitude = abs(change) >= 10 ? String(format: "%.0f", abs(change)) : String(format: "%.1f", abs(change))
        let sign = flat ? "±" : (change > 0 ? "+" : TelosType.minus)
        return HStack(spacing: TelosSpace.xxs) {
            Image(systemName: flat ? "arrow.right" : (change > 0 ? "arrow.up" : "arrow.down"))
                .font(TelosType.glyphDelta)
                .accessibilityHidden(true)
            Text(verbatim: sign + (flat ? "0" : magnitude) + suffix)
                .font(TelosType.numeralXS)
        }
        .foregroundStyle(tint)
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            HStack(spacing: TelosSpace.xs) {
                Image(systemName: "sparkles")
                    .font(TelosType.caption)
                    .accessibilityHidden(true)
                Text("THE SYSTEM").telosScale()
            }
            .foregroundStyle(TelosColor.diagSignal)
            if let summary = model.summary {
                Text(summary)
                    .font(TelosType.body)
                    .foregroundStyle(TelosColor.diagText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.summaryUnavailable {
                Text("No written brief this morning: the coach needs its connection and data access in Settings.")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.diagMuted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: TelosSpace.s) {
                    ProgressView().tint(TelosColor.diagText)
                    Text("Writing today's brief…")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.diagMuted)
                }
            }
        }
        .padding(TelosSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagCard()
    }

    /// THE WEEK IN REVIEW, Sundays: this week's mean of each headline figure with the change against last
    /// week (lower resting HR reads as good news), the metric that moved most, and one line for the week
    /// ahead. The figures are `WeeklyDigest`'s own; Effort is printed on the wearer's scale.
    private func weekReviewCard(_ digest: WeeklyDigest) -> some View {
        let factor = UnitPrefs.currentEffortDisplayFactor()
        let order: [WeeklyMetric] = [.charge, .effort, .rest, .rhr, .hrv]
        let rows = order.compactMap { digest.summary($0) }.filter { $0.thisWeek.n > 0 }
        let mover = DailyBriefModel.biggestMover(digest)
        return VStack(alignment: .leading, spacing: TelosSpace.s) {
            HStack(alignment: .firstTextBaseline) {
                DiagOverline("Week in review")
                Spacer(minLength: TelosSpace.s)
                Text(verbatim: weeklyDigestRangeLabel(digest))
                    .font(TelosType.scaleNumber)
                    .foregroundStyle(TelosColor.diagMuted)
            }
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.metric.rawValue) { index, row in
                    weekRow(row, factor: row.metric == .effort ? factor : 1)
                    if index < rows.count - 1 {
                        Rectangle().fill(TelosColor.diagLine).frame(height: TelosStroke.line)
                    }
                }
            }
            if let mover {
                Text(verbatim: "Biggest mover: " + mover.metric.label + " "
                     + Self.signedChange(mover.wowDelta * (mover.metric == .effort ? factor : 1), unit: mover.metric.unit))
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.diagText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: DailyBriefModel.weekFocus(digest))
                .font(TelosType.subhead)
                .foregroundStyle(TelosColor.diagMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(TelosSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagCard()
    }

    /// One metric: this week's mean, last week's beside it, and the change as an arrow. A side with no
    /// reading last week shows a dash, not a zero change.
    private func weekRow(_ s: WeeklyMetricSummary, factor: Double) -> some View {
        let unit = s.metric.unit.isEmpty ? "" : " " + s.metric.unit
        let decimals = (s.metric == .effort && factor != 1) ? "%.1f" : "%.0f"
        let hasLast = s.weekOverWeek.previous.n > 0
        return HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
            Text(verbatim: s.metric.label)
                .font(TelosType.scaleNumber)
                .textCase(.uppercase)
                .foregroundStyle(TelosColor.diagMuted)
            Spacer(minLength: TelosSpace.s)
            Text(verbatim: String(format: decimals, s.thisWeek.mean * factor) + unit)
                .font(TelosType.numeralS)
                .foregroundStyle(TelosColor.diagText)
            if hasLast {
                Text(verbatim: "vs " + String(format: decimals, s.weekOverWeek.previous.mean * factor))
                    .font(TelosType.numeralXS)
                    .foregroundStyle(TelosColor.diagMuted)
            }
            Group {
                if hasLast {
                    // Effort up is neither good nor bad news on its own: untinted.
                    trendLabel(s.wowDelta * factor, higherIsBetter: s.metric == .effort ? nil : s.metric.higherIsBetter,
                               suffix: "")
                } else {
                    Text(TelosType.absent)
                        .font(TelosType.numeralXS)
                        .foregroundStyle(TelosColor.diagMuted)
                }
            }
            .frame(minWidth: 64, alignment: .trailing)
        }
        .padding(.vertical, TelosSpace.s)
        .accessibilityElement(children: .combine)
    }

    /// "+4 bpm" / "−3" — the signed change, whole units (one decimal under 10).
    private static func signedChange(_ change: Double, unit: String) -> String {
        let magnitude = abs(change) >= 10 ? String(format: "%.0f", abs(change)) : String(format: "%.1f", abs(change))
        let sign = change > 0 ? "+" : (change < 0 ? TelosType.minus : "±")
        return sign + magnitude + (unit.isEmpty ? "" : " " + unit)
    }

    /// Learn's study guideline for today, in the daylight card's register. Only for a wearer who has used
    /// Learn (`DailyBriefModel.studyHours` is nil otherwise).
    private func studyCard(_ budget: StudyBudget) -> some View {
        HStack(alignment: .top, spacing: TelosSpace.m) {
            Image(systemName: "book.fill")
                .font(TelosType.title2)
                .foregroundStyle(TelosColor.violetInk)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: TelosSpace.xs) {
                Text(verbatim: "Study today: about " + LearnFormat.hours(budget.totalHours))
                    .font(TelosType.diagnosticS)
                    .foregroundStyle(TelosColor.diagText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: Self.studyDetail(budget))
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.diagMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Text("A guideline from your sleep, today's load and your feedback")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.diagMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(TelosSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagCard()
    }

    /// The factors that lowered today's guideline, or that none did; plus the calibration note.
    private static func studyDetail(_ budget: StudyBudget) -> String {
        var text: String = budget.factors.isEmpty
            ? "No reductions today."
            : budget.factors.map { $0.label }.joined(separator: " \u{00B7} ") + "."
        if budget.calibrating { text += " Still calibrating to you." }
        return text
    }

    private var daylightCard: some View {
        HStack(alignment: .top, spacing: TelosSpace.m) {
            Image(systemName: "sun.max.fill")
                .font(TelosType.title2)
                .foregroundStyle(TelosColor.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: TelosSpace.xs) {
                Text("Get daylight in the next hour")
                    .font(TelosType.diagnosticS)
                    .foregroundStyle(TelosColor.diagText)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Ten minutes outside in sun, twenty to thirty under cloud. Morning light sets the clock that decides when you get tired tonight.")
                    .font(TelosType.subhead)
                    .foregroundStyle(TelosColor.diagMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(TelosSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .diagCard()
    }
}

// MARK: - The day's gear
//
// The last page, and the only one where the wearer decides something about the day ahead rather than
// reporting on the night behind it: three gears, and the day's quest targets follow from the choice.
//
// THE CHOICE SETS THE MULTIPLIER, NEVER THE NUMBER. "Relentless" does not mean fifteen thousand steps;
// it means 1.35 × what this wearer's own median already is, the top of the band today's charge
// recommends, their own sleep need. The whole table is `QuestDifficulty.Scale`, and the numbers each
// card shows are the real targets, computed from the real baselines before the wearer commits — so the
// choice is made against what it will actually ask for rather than against an adjective.
//
// PREVIEW == ISSUED. The cards read the SAME composer the issuer does (`QuestPlanComposer.targets`): the
// week plan's bounds for the day, an illness heads-up, the running trial's excluded metrics, and the
// gear floor (a day already issued at a higher gear keeps it — `QuestGearFloor`). A card that showed
// the raw gear table would promise targets the issuer then bounds differently.
//
// A GEAR CANNOT INVENT A TARGET. Every card lists only the directives this wearer's data can actually
// scale and check (`QuestBaselineReader`, `QuestDayPlan`); a metric with no baseline produces no
// directive, and a card that can offer nothing says so instead of promising three of them.
//
// THE LEVEL STAYS ON SCREEN, as asked — and it is what orders the directives: the day leads with
// whatever moves the level's weakest MEASURED part. An abstaining part is never called weak
// (`QuestDayPlan.focus`), because a part with no data behind it is not a low score.

struct DifficultyChoiceView: View {
    @ObservedObject var brief: DailyBriefModel
    var presentedAt: Date = Date()
    let onDone: () -> Void
    /// Where this page sits in the flow, for the progress strip.
    var step: Int = 0
    var total: Int = 1

    @EnvironmentObject private var repo: Repository
    /// NOT observed: the coach publishes on every streamed chunk, and this view only calls it from
    /// actions. Observing it re-rendered the whole view per chunk while any generation ran.
    @Environment(\.coachEngine) private var coachRef
    private var coach: AICoachEngine { requireCoach(coachRef) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var baseline: QuestBaseline?
    @State private var loaded = false
    @State private var selection: QuestDifficulty?

    /// The quest day the choice is recorded for — the same key the quests themselves carry.
    private var dayKey: String { DailyMissionStore.dayKey() }

    /// TODAY's own written level, or nil. Read from the ledger like every other surface, and only when
    /// the level day IS today: a stand-in from an earlier day is not this morning's number, and ordering
    /// the day's directives by yesterday's weakest part would be aiming at the wrong thing.
    private var breakdown: LevelBreakdown? {
        let calendar = Calendar.current
        let key = LevelWiring.key(from: LevelDayFreeze.levelDay(calendar: calendar), calendar: calendar)
        guard key == LevelWiring.key(from: presentedAt, calendar: calendar) else { return nil }
        return LevelLedger.shared.entry(key)?.breakdown
    }

    private var focus: LevelPart? { QuestDayPlan.focus(breakdown) }

    /// The gear a pick actually runs at: the pick, unless today's plan already went out higher.
    private func effectiveGear(_ picked: QuestDifficulty) -> QuestDifficulty {
        QuestGearFloor.effective(picked: picked, issued: QuestGearFloor.issued(for: dayKey))
    }

    var body: some View {
        VStack(spacing: 0) {
            MorningProgress(step: step, total: total)
                .padding(.horizontal, TelosSpace.xl)
                .padding(.top, TelosSpace.m)
            ScrollView {
                VStack(alignment: .leading, spacing: TelosSpace.l) {
                    DiagOverline("TODAY'S GEAR")
                        .padding(.top, TelosSpace.l)
                    levelStrip
                    Text("How hard is today?")
                        .font(TelosType.diagnostic)
                        .tracking(TelosType.Tracking.diagnostic)
                        .foregroundStyle(TelosColor.diagText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(lead)
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.diagMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: TelosSpace.m) {
                        ForEach(QuestDifficulty.allCases, id: \.rawValue) { difficulty in
                            DifficultyCard(difficulty: difficulty,
                                           targets: targets(difficulty),
                                           loaded: loaded,
                                           selected: selection == difficulty) {
                                TelosHaptics.play(.select)
                                withAnimation(TelosMotion.gated(TelosMotion.select, reduced: reduceMotion)) {
                                    selection = difficulty
                                }
                            }
                        }
                    }
                    downgradeNote
                }
                .padding(.horizontal, TelosSpace.xl)
                .padding(.bottom, TelosSpace.l)
            }
            VStack(spacing: TelosSpace.s) {
                confirmButton
                // THE WAY OUT. A wearer who wants no directives today must be able to say so; a flow
                // that cannot be left without accepting a commitment is a flow people force-quit.
                Button {
                    TelosHaptics.play(.tap)
                    onDone()
                } label: {
                    Text("Not today")
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.diagMuted)
                        .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TelosPressButtonStyle())
            }
            .padding(.horizontal, TelosSpace.xl)
            .padding(.bottom, TelosSpace.m)
        }
        .task {
            baseline = await QuestBaselineReader.read(repo: repo, day: dayKey)
            loaded = true
        }
    }

    /// What the targets are built from, and — when the level has one — which part the day leads with.
    private var lead: String {
        let common = "Every target below is scaled from your own numbers: your median steps, your sleep "
            + "need, the effort band today's charge recommends."
        guard let focus else { return common }
        return common + " The day leads with \(Self.partName(focus)) — the measured part of your level "
            + "with the most room in it."
    }

    /// A downward re-pick on a day already issued higher keeps the higher gear's targets — said under the
    /// cards, before LOCK IT IN, rather than discovered afterwards (`QuestGearFloor.downgradeNote`).
    @ViewBuilder
    private var downgradeNote: some View {
        if let picked = selection {
            let held = effectiveGear(picked)
            if QuestGearFloor.downgradeNote(picked: picked, held: held) != nil {
                Text("Today's quests already went out at \(held.title). The gear can go up once the day is issued, not down, so \(held.title)'s targets stand.")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The level, small, so it is in view while the choice is made — the same ledger figure the brief
    /// showed, never a second reading of it.
    private var levelStrip: some View {
        HStack(alignment: .firstTextBaseline, spacing: TelosSpace.m) {
            Text(brief.level.map { "\(Int($0.rounded()))" } ?? TelosType.absent)
                .telosNumeral(.numeralL)
                .foregroundStyle(brief.level == nil ? TelosColor.diagMuted : TelosColor.diagText)
            VStack(alignment: .leading, spacing: TelosSpace.xxs) {
                DiagOverline("YOUR LEVEL TODAY")
                if brief.level == nil {
                    Text(brief.noNight ? "Last night wasn't recorded." : "Not set yet.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.diagMuted)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    /// EXACTLY what issuing would produce for this pick: the gear floor applied first, then the week
    /// plan's bounds, the illness heads-up and the running trial's exclusions (`QuestPlanComposer`).
    private func targets(_ difficulty: QuestDifficulty) -> [QuestPlanTarget] {
        guard let baseline else { return [] }
        return QuestPlanComposer.targets(baseline: baseline, difficulty: effectiveGear(difficulty),
                                         focus: focus, day: dayKey, repo: repo)
    }

    private var confirmButton: some View {
        DiagPrimaryButton(title: "LOCK IT IN", enabled: selection != nil) {
            guard let difficulty = selection else { return }
            TelosHaptics.play(.commit)
            // CHOOSE, THEN GENERATE. The choice is recorded first so Today can name the day's gear the
            // moment it draws, and the quests are issued from it — replacing whatever an earlier pick
            // for the same day left behind (`QuestIssuer.issuePlan`). The recorded gear is the EFFECTIVE
            // one: a downward re-pick on an issued day keeps the higher gear (the issuer does the same).
            QuestModeStore.shared.set(effectiveGear(difficulty), for: dayKey)
            // The issuing runs in a task of its OWN, not the view's: naming each quest is a round trip
            // to the coach, and this view is about to go away. The same shape `finishEntry` uses for the
            // dream it has just saved.
            let repo = self.repo
            let coach = self.coach
            let focus = self.focus
            let day = self.dayKey
            Task { @MainActor in
                await QuestIssuer.issuePlan(difficulty, repo: repo, coach: coach, focus: focus,
                                            dayKey: day)
            }
            onDone()
        }
    }

    /// The level part in the words the level's own surfaces use.
    static func partName(_ part: LevelPart) -> String {
        switch part {
        case .sleep: return "sleep"
        case .heart: return "heart"
        case .lungs: return "lungs"
        case .muscle: return "muscle"
        case .focus: return "focus"
        }
    }
}

/// One gear: its name, what it costs, and the directives it would actually issue.
private struct DifficultyCard: View {
    let difficulty: QuestDifficulty
    let targets: [QuestPlanTarget]
    /// Whether the baselines have been read. Before that the card shows nothing rather than an empty
    /// state — "no targets" and "not looked yet" are different things.
    let loaded: Bool
    let selected: Bool
    let action: () -> Void

    private var symbol: String {
        switch difficulty {
        case .steady: return "tortoise.fill"
        case .push: return "figure.run"
        case .relentless: return "flame.fill"
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                HStack(spacing: TelosSpace.l) {
                    Image(systemName: symbol)
                        .font(TelosType.title2)
                        .foregroundStyle(selected ? TelosColor.diagSignal : TelosColor.diagMuted)
                        .frame(width: 36)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: TelosSpace.xs) {
                        Text(difficulty.title)
                            .font(TelosType.diagnosticS)
                            .foregroundStyle(TelosColor.diagText)
                        Text(difficulty.blurb)
                            .font(TelosType.subhead)
                            .foregroundStyle(TelosColor.diagMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: TelosSpace.s)
                    DiagRadio(selected: selected)
                }
                if loaded { plan }
            }
            .padding(TelosSpace.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .diagCard(stroke: selected ? TelosColor.diagSignal : TelosColor.diagLine,
                      lineWidth: selected ? TelosStroke.data : TelosStroke.line)
            .contentShape(Rectangle())
        }
        .buttonStyle(TelosPressButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var plan: some View {
        if targets.isEmpty {
            // HONEST, NOT EMPTY. A wearer with no history yet is told why there is nothing here rather
            // than being handed targets off a population average.
            Text("Nothing to scale a target from yet: a few more days of your own steps, sleep and "
                 + "training, and this fills in.")
                .font(TelosType.footnote)
                .foregroundStyle(TelosColor.diagMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 36 + TelosSpace.l)
        } else {
            VStack(alignment: .leading, spacing: TelosSpace.xs) {
                ForEach(targets, id: \.id) { target in
                    HStack(alignment: .top, spacing: TelosSpace.s) {
                        Text(verbatim: "·").foregroundStyle(TelosColor.diagMuted)
                        Text(target.target)
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.diagText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.leading, 36 + TelosSpace.l)
        }
    }
}

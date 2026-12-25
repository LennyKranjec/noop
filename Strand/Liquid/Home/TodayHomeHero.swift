import SwiftUI
import Combine
import StrandDesign
import StrandAnalytics

// TodayHomeHero.swift — the Telos hero at the top of Today, 1:1 with docs/design-ref/telos-v2-today.jpg,
// adapted to the app's real data (DESIGN_V2 VISUAL DIRECTION + decision 18).
//
// Pieces, top to bottom (the header row and the trio / strip / mission live in LiquidTodayView,
// TodayTrioHeroView and StateTileViews):
//   • `HomeLevelOrbRow`       — LEVEL block with today's small quest ring under it · the large pentagon of the
//                               five parts (tap → the Level timeline).
//   • `HomeContextPillRow`    — "date | steps | temperature | humidity".
//   • `HomeWindowAdvicePill`  — the window-advice pill, ONLY while there is a window instruction.
//   • `HomeVitalsStrip`       — the glass strip of three compact metrics.
//
// NARROW OBSERVATION (§2.1 rule 5). Each leaf observes only the store it draws: the Level row the
// `LevelBarModel` (publishes a few times a day), the ring the `QuestStore`, the pills only the room
// reading (`BedroomClimate.$latest`, de-duplicated).
// Nothing here observes AppModel, LiveState or Repository — the slow per-day figures come in as values.
//
// COST (§2.1 rule 8): idle Today runs NO frame clock. The pentagon opens once per new level (0.9 s), then rests.
// Everything else is static shapes; rings animate only when their value changes. The window advice is re-checked
// once a minute (a Combine timer in `HomeWindowAdviceTicker`, not a frame clock). No material, no blur,
// no glow, no shadow (decision 19: clinical, not a toy).

// MARK: - Level · pentagon · progress ring

struct HomeLevelOrbRow: View {
    /// The store the Level loads from (not observed — the refresh tick below is the trigger).
    let repo: Repository
    let refreshTick: Int
    let onOpenLevel: () -> Void

    /// NOT observed (perf): the model also publishes the sheet's history, and each publish re-rendered this row.
    private var levelBar: LevelBarModel { LevelBarModel.shared }
    /// The only values drawn here, each de-duplicated (see the `onReceive`s below).
    @State private var trend: LevelTrendSnapshot? = LevelBarModel.shared.trend
    /// The two personal-best lines, from the whole ledger: never the Level sheet's span.
    @State private var bestsAll: [LevelPart: Double] = LevelBarModel.shared.partBestsAll
    @State private var bests30: [LevelPart: Double] = LevelBarModel.shared.partBests30
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let pentagonSide: CGFloat = 252
    /// The quest ring under the Level block: small, so the pentagon gets the rest of the width.
    private static let ringSide: CGFloat = 54

    var body: some View {
        let breakdown = trend?.now
        let pending = trend?.pendingToday == true
        let block = HomeLevelBlock(breakdown: breakdown,
                                   yesterday: trend?.yesterdayLevel,
                                   pending: pending,
                                   pendingReason: trend?.pendingReason,
                                   onOpen: onOpenLevel)
        Group {
            if typeSize.isAccessibilitySize {
                // Large text: the pentagon on its own line, the Level and the ring beneath — no overlap.
                VStack(alignment: .leading, spacing: TelosSpace.m) {
                    pentagon(breakdown, weekAgo: trend?.weekAgo, pending: pending)
                        .frame(height: Self.pentagonSide)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .topTrailing) { bestLegend }
                    block
                    leverFrame
                    if MissionsFeature.enabled { HomeQuestProgressRing(diameter: Self.ringSide) }
                }
            } else {
                // TWO COLUMNS, NOTHING ON THE PENTAGON (owner: the ring overlapped the blob). The Level (and the
                // quest ring while missions are on) share the left one; the pentagon takes everything that is left.
                HStack(alignment: .center, spacing: TelosSpace.s) {
                    VStack(alignment: .leading, spacing: TelosSpace.s) {
                        block
                        // THE WEAKEST PARTS, small, as the strip over the other tabs shows them (owner, 2026-12).
                        leverFrame
                        if MissionsFeature.enabled { HomeQuestProgressRing(diameter: Self.ringSide) }
                    }
                    .layoutPriority(1)
                    pentagon(breakdown, weekAgo: trend?.weekAgo, pending: pending)
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.pentagonSide)
                        .overlay(alignment: .topTrailing) { bestLegend }
                }
            }
        }
        // Deduplicated by the tick inside the model: the shell asks for the same tick, so this is a no-op
        // on iOS and the only trigger on a host (macOS) whose shell never asks.
        .task(id: refreshTick) { await levelBar.refresh(repo: repo, tick: refreshTick) }
        .onReceive(levelBar.$trend.removeDuplicates()) { next in
            if trend != next { trend = next }
        }
        .onReceive(levelBar.$partBestsAll.removeDuplicates()) { next in
            if bestsAll != next { bestsAll = next }
        }
        .onReceive(levelBar.$partBests30.removeDuplicates()) { next in
            if bests30 != next { bests30 = next }
        }
    }

    /// THE WEAKEST PARTS, FRAMED (owner, 2026-12): a thin dashed rounded box in a soft warning tint. Static;
    /// no box when there are no levers to show.
    @ViewBuilder private var leverFrame: some View {
        if !(trend?.shownLevers ?? []).isEmpty {
            LevelLeverCluster(trend: trend, alignment: .leading)
                .padding(TelosSpace.xs)
                .background(TelosColor.critical.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: TelosRadius.control, style: .continuous)
                    .strokeBorder(TelosColor.critical.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
        }
    }

    /// What the two best lines mean, in the pentagon's free top-trailing corner. Only once there is a best.
    @ViewBuilder private var bestLegend: some View {
        if !bestsAll.isEmpty || !bests30.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                HomeBestLegendRow(color: TelosColor.bestGold.opacity(0.85), dashed: false, text: "All")
                HomeBestLegendRow(color: radarBest30Color.opacity(0.9), dashed: true, text: "30 T")
            }
            .allowsHitTesting(false)   // taps fall through to the pentagon
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Bestwerte: Linie gesamt, gestrichelt 30 Tage"))
        }
    }

    /// The five parts as a pentagon, as a button: tap → the Level timeline, like the number beside it.
    private func pentagon(_ breakdown: LevelBreakdown?, weekAgo: LevelBreakdown?, pending: Bool) -> some View {
        Button {
            TelosHaptics.play(.select)
            onOpenLevel()
        } label: {
            LevelPentagonHero(breakdown: breakdown, weekAgo: weekAgo, pending: pending,
                              best: bestsAll.isEmpty ? nil : bestsAll,
                              best30: bests30.isEmpty ? nil : bests30)
                .equatable()   // Today re-renders this row often; equal inputs skip the pentagon
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(Text(verbatim: LevelPart.allCases.map { part -> String in
            let score = breakdown?.components.first { $0.part == part }?.score
            let before = weekAgo?.components.first { $0.part == part }?.score
            let trend = LevelPartTrend.change(now: score, before: before).map { ($0.value < 0 ? ", −" : ", +") + $0.text } ?? ""
            return levelPartLabel(part) + " " + (score.map { TelosFormat.integer($0) } ?? String(localized: "not measured")) + trend
        }.joined(separator: ", ")))
        .accessibilityHint(Text("Opens the level timeline"))
    }
}

/// One legend row for the pentagon's best lines: a short line sample (solid or dashed) and its word.
private struct HomeBestLegendRow: View {
    let color: Color
    let dashed: Bool
    let text: String

    var body: some View {
        let dash: [CGFloat] = dashed ? [3, 2] : []
        let width: CGFloat = dashed ? 1.5 : 1
        return HStack(spacing: 4) {
            HomeLegendStroke()
                .stroke(color, style: StrokeStyle(lineWidth: width, dash: dash))
                .frame(width: 14, height: 2)
            Text(verbatim: text)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TelosColor.textSecondary)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

/// A horizontal line through the middle of its frame.
private struct HomeLegendStroke: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// LEVEL · the big number · ↑ +N pts · the step multiplier. (The tier word is off Home: owner, 2026-12.)
private struct HomeLevelBlock: View {
    let breakdown: LevelBreakdown?
    let yesterday: Double?
    let pending: Bool
    /// What the night still lacks, or when the level is set.
    var pendingReason: String?
    let onOpen: () -> Void

    var body: some View {
        let level = breakdown?.level
        let delta = HomeHeroMapping.levelDelta(now: level, yesterday: yesterday)
        Button {
            TelosHaptics.play(.select)
            onOpen()
        } label: {
            VStack(alignment: .leading, spacing: TelosSpace.xs) {
                Text("Level")
                    .telosScale()
                    .textCase(.uppercase)
                    .foregroundStyle(TelosColor.textSecondary)
                if let level {
                    // UNBOUNDED: printed as it is, never clamped. The stand-in day (today's not written yet)
                    // is dimmed like the level strip dims it, and says why below.
                    Text(verbatim: TelosFormat.integer(level))
                        .telosLevelNumeral(.hero)
                        .foregroundStyle(pending ? TelosColor.textSecondary : TelosColor.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        // LIFTED (owner, 2026-12): a soft dark drop, and a faint mint glow so the depth still
                        // reads on the dark ground. Static text shadows, nothing animates.
                        .shadow(color: Color.black.opacity(0.55), radius: 2.5, x: 0, y: 2)
                        .shadow(color: TelosColor.mint.opacity(0.22), radius: 7, x: 0, y: 0)
                } else {
                    Text(verbatim: TelosType.absent)
                        .telosNumeral(.hero)
                        .foregroundStyle(TelosColor.textTertiary)
                    Text("Not enough data yet")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let delta {
                    deltaRow(delta)
                }
                if let breakdown {
                    // The step multiplier the Level was taken with — the reference's "◇ × 1.00", named
                    // honestly by its glyph: the one factor that scales the whole figure.
                    HStack(spacing: TelosSpace.xs) {
                        Image(systemName: "shoeprints.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(verbatim: String(format: "×%.2f", breakdown.stepPenalty))
                            .font(TelosType.numeralXS)
                    }
                    .foregroundStyle(breakdown.stepPenalty < 0.995 ? TelosColor.warning : TelosColor.textSecondary)
                }
                if pending {
                    Text("Waiting for today's night")
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let pendingReason {
                        Text(verbatim: pendingReason)
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: 124, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityText(level: level, delta: delta)))
        .accessibilityHint(Text("Opens the level timeline"))
    }

    private func deltaRow(_ delta: Double) -> some View {
        let flat = abs(delta) < 0.5
        let tint: Color = flat ? TelosColor.textTertiary : (delta > 0 ? TelosColor.positive : TelosColor.critical)
        return HStack(spacing: TelosSpace.xs) {
            if !flat {
                Image(systemName: delta > 0 ? "arrow.up" : "arrow.down")
                    .font(TelosType.glyphDelta)
            }
            Text(verbatim: HomeHeroMapping.deltaText(delta))
                .font(TelosType.numeralXS)
        }
        .foregroundStyle(tint)
    }

    private func accessibilityText(level: Double?, delta: Double?) -> String {
        guard let level else { return String(localized: "Level, no data yet") }
        var parts = [String(localized: "Level \(TelosFormat.integer(level))")]
        if let delta { parts.append(String(localized: "\(HomeHeroMapping.deltaText(delta)) since yesterday")) }
        if pending { parts.append(String(localized: "Waiting for today's night")) }
        if pending, let pendingReason { parts.append(pendingReason) }
        return parts.joined(separator: ", ")
    }
}

/// The reference's "87 % OPTIMAL" ring — small, in the hero's bottom-trailing corner — bound to a real figure: the share of TODAY'S QUESTS the wearer
/// took on that the data has already closed. Labelled for exactly that ("QUESTS", "2 of 3 done"); with
/// nothing taken on it shows the honest empty ring, never "0 %".
struct HomeQuestProgressRing: View {
    let diameter: CGFloat
    @ObservedObject private var store = QuestStore.shared

    var body: some View {
        let progress = HomeHeroMapping.questProgress(store.quests, dayKey: DailyMissionStore.dayKey())
        VStack(spacing: 2) {
            ZStack {
                // Static tick bezel around the thin ring (Canvas, redrawn only when the value changes).
                TelosBezel(value: progress?.percent, range: 0...100, color: TelosColor.mint)
                // Small ring: the word moves out under it, where it stays legible.
                TelosRing(value: progress?.percent, color: TelosColor.mint, diameter: diameter * 0.82,
                          unit: "%", accessibilityLabel: Text("Today's quests"))
            }
            .frame(width: diameter, height: diameter)
            Text("Quests")
                .telosScale()
                .textCase(.uppercase)
                .foregroundStyle(TelosColor.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Group {
                if let progress {
                    Text("\(progress.done) of \(progress.total) done")
                } else {
                    Text("None taken on yet")
                }
            }
            .font(TelosType.caption)
            .foregroundStyle(TelosColor.textTertiary)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: diameter)
    }
}

// MARK: - The pill row

/// "Tue, Sep 29 | 6,412 steps | 22.0° | 50 %". The date segment is the day picker (the old title's job). The
/// steps are the shown day's (the same resolved figure as Home's steps tile; "est." when that is an
/// estimate; owner, 2026-12: steps in place of the word "Today"). The temperature and humidity are the
/// ROOM's when a sensor is set up; without one the temperature is the outdoor forecast's (its own glyph says
/// so) and the humidity is "—" — the app has no other humidity.
struct HomeContextPillRow: View {
    let dateText: String
    /// The shown day's steps, nil when there is no figure.
    let steps: Int?
    /// The figure is an estimate (an uncalibrated counter or the motion estimate).
    let stepsEstimated: Bool
    let weather: WeatherNow?
    let onPickDay: () -> Void

    /// The last room reading, through a de-duplicated publisher: the sensor's other publishes (scan state,
    /// the heard list) never re-render this row.
    @State private var room: ClimateReading?

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onPickDay) {
                Text(verbatim: dateText)
                    .font(TelosType.subhead.weight(.semibold))
                    .foregroundStyle(TelosColor.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(minHeight: TelosSpace.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("\(dateText). Tap to pick a day."))
            Spacer(minLength: TelosSpace.s)
            divider
            stepsSegment
                .padding(.horizontal, TelosSpace.s)
            divider
            temperature
                .padding(.horizontal, TelosSpace.s)
            divider
            humidity
                .padding(.leading, TelosSpace.s)
        }
        .padding(.horizontal, TelosSpace.l)
        .frame(maxWidth: .infinity)
        .background(NoopPanelSurface(cornerRadius: 24))
        .onReceive(BedroomClimate.shared.$latest.removeDuplicates()) { room = $0 }
    }

    private var divider: some View {
        Rectangle().fill(TelosColor.line).frame(width: TelosStroke.line, height: 20)
    }

    /// The day's steps, styled like the room figures beside it.
    @ViewBuilder
    private var stepsSegment: some View {
        if let steps {
            HStack(alignment: .firstTextBaseline, spacing: TelosSpace.xxs) {
                segment(glyph: "figure.walk", tint: TelosColor.amber, text: TelosFormat.integer(Double(steps)))
                if stepsEstimated {
                    Text("est.")
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(stepsEstimated
                ? String(localized: "\(steps) steps, estimated")
                : String(localized: "\(steps) steps")))
        } else {
            segment(glyph: "figure.walk", tint: TelosColor.textTertiary, text: TelosType.absent)
                .accessibilityLabel(Text("Steps, no figure"))
        }
    }

    @ViewBuilder
    private var temperature: some View {
        if let r = room {
            segment(glyph: "thermometer.medium", tint: TelosColor.amber, text: String(format: "%.1f°", r.temperatureC))
                .accessibilityLabel(Text(String(format: String(localized: "Room %.1f degrees"), r.temperatureC)))
        } else if let w = weather {
            segment(glyph: w.symbol, tint: TelosColor.amber, text: "\(Int(w.temperatureC.rounded()))°")
                .accessibilityLabel(Text("Outside \(Int(w.temperatureC.rounded())) degrees"))
        } else {
            segment(glyph: "thermometer.medium", tint: TelosColor.textTertiary, text: TelosType.absent)
                .accessibilityLabel(Text("Temperature, no reading"))
        }
    }

    @ViewBuilder
    private var humidity: some View {
        if let r = room {
            segment(glyph: "humidity.fill", tint: TelosColor.amber, text: String(format: "%.0f%%", r.humidityPct))
                .accessibilityLabel(Text(String(format: String(localized: "Room humidity %.0f percent"), r.humidityPct)))
        } else {
            segment(glyph: "humidity", tint: TelosColor.textTertiary, text: TelosType.absent)
                .accessibilityLabel(Text("Humidity, no room sensor"))
        }
    }

    private func segment(glyph: String, tint: Color, text: String) -> some View {
        HStack(spacing: TelosSpace.xs) {
            Image(systemName: glyph)
                .font(TelosType.glyphRow)
                .foregroundStyle(tint)
            Text(verbatim: text)
                .font(TelosType.numeralS)
                .foregroundStyle(TelosColor.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .ignore)
    }
}

// MARK: - The window-advice pill

/// "Open now · shut 10:35 ›" — the room's window advice (`WindowAdvicePlan`, the same advice the old room
/// chip carried). Tap → the room screen.
///
/// ONLY WHILE THERE IS SOMETHING TO DO (owner direction): with no room sensor, or with advice that has no
/// window instruction right now, NOTHING renders — no placeholder pill, no "set up a sensor" pill (the
/// sensor setup lives in Settings / the room screen). A clinical capsule, no glow (decision 19).
struct HomeWindowAdvicePill: View {
    /// Kept for the call site; the hero no longer offers the sensor setup (see above).
    let onSetUp: () -> Void

    @StateObject private var ticker = HomeWindowAdviceTicker()
    @State private var showRoom = false

    var body: some View {
        // No instruction -> no view at all (an empty optional), so the hero's stack keeps no gap for it.
        if let instruction = ticker.instruction {
            Button { showRoom = true } label: {
                pill(text: instruction.phrase)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(instruction.actionLine))
            .accessibilityHint(Text("Opens the room screen"))
            .sheet(isPresented: $showRoom) { BedroomHistoryView() }
        }
    }

    private func pill(text: String) -> some View {
        HStack(spacing: TelosSpace.s) {
            Image(systemName: "wind")
                .font(TelosType.glyphRow)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(TelosType.subhead.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: TelosSpace.s)
            Image(systemName: "chevron.right")
                .font(TelosType.glyphChevron)
                .accessibilityHidden(true)
        }
        .foregroundStyle(TelosColor.textPrimary)
        .padding(.horizontal, TelosSpace.l)
        .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
        .background(NoopPanelSurface(cornerRadius: TelosSpace.hitTarget / 2))
        .contentShape(Capsule())
    }
}

/// Today's window instruction, or nil. Owns the pill's two inputs so the pill can render NOTHING without
/// losing them: the room reading (a de-duplicated publisher, so the sensor's other publishes never wake
/// it) and a once-a-minute re-check (the advice counts down and flips at its boundaries without a new
/// reading). Publishes only when the instruction itself changes.
@MainActor
final class HomeWindowAdviceTicker: ObservableObject {
    struct Instruction: Equatable {
        let phrase: String
        let actionLine: String
    }

    @Published private(set) var instruction: Instruction?
    private var room: ClimateReading?
    private var subscriptions: [AnyCancellable] = []

    init() {
        room = BedroomClimate.shared.latest
        evaluate()
        subscriptions.append(BedroomClimate.shared.$latest
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reading in
                self?.room = reading
                self?.evaluate()
            })
        subscriptions.append(Timer.publish(every: 60, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.evaluate() })
    }

    private func evaluate() {
        var next: Instruction? = nil
        // Read, not observed: it changes only in the sensor setup, and a reading follows it.
        if BedroomClimate.shared.isConfigured {
            let now = Date()
            let advice = WindowAdvicePlan.advice(for: room, now: now)
            if let phrase = advice.chipPhrase(now: now) {
                next = Instruction(phrase: phrase, actionLine: advice.actionLine(now: now))
            }
        }
        if next != instruction { instruction = next }
    }
}

// MARK: - The compact metric strip

/// One of the strip's three compact metrics.
struct HomeStripItem: Identifiable {
    let id: String
    let label: String
    /// The formatted value, or `TelosType.absent`.
    let value: String
    /// A second short line under the value (the UV peak), optional.
    var detail: String? = nil
    /// A second figure under the value with its own small label (resting HR under HRV). With it, both figures
    /// are set a size smaller so the cell keeps its height.
    var secondLabel: String? = nil
    var secondValue: String? = nil
    let glyph: String
    let tint: Color
    /// Where a tap goes; nil = not a link.
    var route: TabRoute? = nil
}

/// The glass strip of three compact metrics (skin temperature · HRV · UV index). Absent values read "—".
struct HomeVitalsStrip: View {
    let items: [HomeStripItem]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: TelosSpace.m))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 0))
        layout {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 && !typeSize.isAccessibilitySize {
                    Rectangle().fill(TelosColor.line).frame(width: TelosStroke.line, height: 30)
                }
                cell(item)
            }
        }
        .padding(.vertical, TelosSpace.m)
        .padding(.horizontal, TelosSpace.s)
        .frame(maxWidth: .infinity)
        .background(NoopPanelSurface(cornerRadius: TelosRadius.card, elevated: true))   // a special tile: lifted
    }

    @ViewBuilder
    private func cell(_ item: HomeStripItem) -> some View {
        if let route = item.route {
            NavigationLink(value: route) { cellBody(item) }
                .buttonStyle(.plain)
        } else {
            cellBody(item)
        }
    }

    private func cellBody(_ item: HomeStripItem) -> some View {
        HStack(spacing: TelosSpace.s) {
            Image(systemName: item.glyph)
                .font(TelosType.glyphField)
                .foregroundStyle(item.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.label)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(verbatim: item.value)
                    .font(item.secondValue == nil ? TelosType.numeralS : TelosType.numeralXS)
                    .foregroundStyle(item.value == TelosType.absent ? TelosColor.textTertiary : TelosColor.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if let second = item.secondValue {
                    HStack(alignment: .firstTextBaseline, spacing: TelosSpace.xxs) {
                        Text(verbatim: item.secondLabel ?? "")
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textTertiary)
                        Text(verbatim: second)
                            .font(TelosType.numeralXS)
                            .foregroundStyle(second == TelosType.absent ? TelosColor.textTertiary : TelosColor.textPrimary)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                }
                if let detail = item.detail {
                    Text(verbatim: detail)
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, TelosSpace.s)
        .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

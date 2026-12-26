import SwiftUI
import Combine
import StrandDesign
import StrandAnalytics
import WhoopProtocol

// RoomHistoryView.swift — the desk display's readings: on Home, and opened up.
//
// FOUR LINES IN ONE PICTURE, each on its own FIXED scale (`RoomHistory.Scale`), so the same height always
// means the same value and a quiet day looks quiet. Study phases and sleep are bands with their symbol on top,
// as workouts are in the heart-rate chart. A hole in the readings is a hole in the line.
//
// COST: the lines are one `Canvas`, redrawn only when the model or the chosen lines change. The finger's rule
// and callout are a layer of their own.

// MARK: - Look and wording of a line

extension RoomLine {
    /// Which lines are switched off, shared by Home and the opened chart.
    static let hiddenKey = "roomChart.hiddenLines"

    static func hidden(_ raw: String) -> Set<RoomLine> {
        Set(raw.split(separator: ",").compactMap { RoomLine(rawValue: String($0)) })
    }

    static func raw(_ hidden: Set<RoomLine>) -> String { hidden.map(\.rawValue).sorted().joined(separator: ",") }

    var title: String {
        switch self {
        case .co2: return "CO₂"
        case .light: return String(localized: "Room light")
        case .humidity: return String(localized: "Humidity")
        case .temperature: return String(localized: "Temperature")
        }
    }

    var tint: Color {
        switch self {
        case .co2: return TelosColor.positive
        case .light: return TelosColor.warning
        case .humidity: return TelosColor.effort
        case .temperature: return TelosColor.violetInk
        }
    }

    /// CO₂ is coloured by its height: from 900 ppm orange, from 1,150 ppm red.
    static func co2Tint(_ ppm: Double) -> Color {
        ppm > 1_150 ? TelosColor.critical : (ppm > 900 ? TelosColor.orange : TelosColor.positive)
    }

    func tint(at value: Double?) -> Color {
        if self == .co2, let value { return Self.co2Tint(value) }
        return tint
    }

    /// The fixed scale's two ends, for the legend.
    var scaleText: String {
        switch self {
        case .co2: return "400–2000 ppm"
        case .light: return "1–1000 lx"
        case .humidity: return "20–80 %"
        case .temperature: return "15–30 °C"
        }
    }

    func format(_ value: Double) -> String {
        switch self {
        case .co2: return RoomText.number(value) + " ppm"
        case .light: return RoomText.number(value) + " lx"
        case .humidity: return RoomText.number(value) + " %"
        case .temperature: return RoomText.number(value, digits: 1) + " °C"
        }
    }

    func value(_ sample: DisplayRoomSample) -> Double? {
        switch self {
        case .co2: return sample.co2Ppm.map(Double.init)
        case .light: return sample.lux.map(Double.init)
        case .humidity: return sample.humidityPct.map(Double.init)
        case .temperature: return sample.temperatureC
        }
    }
}

enum RoomText {
    static func number(_ value: Double, digits: Int = 0) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).locale(AppLanguage.activeLocale))
    }

    static func date(_ ts: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(ts)) }

    static func time(_ ts: Int) -> String {
        date(ts).formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLanguage.activeLocale))
    }

    static func day(_ ts: Int) -> String {
        date(ts).formatted(.dateTime.day().month(.abbreviated).locale(AppLanguage.activeLocale))
    }

    static func weekday(_ ts: Int) -> String {
        date(ts).formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).locale(AppLanguage.activeLocale))
    }

    static func duration(_ seconds: Int) -> String {
        let minutes = (seconds + 30) / 60
        return minutes < 60 ? String(localized: "\(minutes) min") : String(localized: "\(minutes / 60)h \(minutes % 60)m")
    }

    /// The one sentence under the chart: what was measured, no judgement.
    static func summary(_ model: RoomChartModel) -> String? {
        switch model.range {
        case .night:
            guard let co2 = model.co2 else { return nil }
            return String(localized: "CO₂ at night averaged \(number(co2.mean)) ppm, at most \(number(Double(co2.max))) at \(time(co2.maxTs)).")
        case .day, .week, .month, .all:
            guard let co2 = model.co2 else { return nil }
            let when = model.range == .day ? time(co2.maxTs) : day(co2.maxTs) + ", " + time(co2.maxTs)
            return String(localized: "CO₂ averaged \(number(co2.mean)) ppm, at most \(number(Double(co2.max))) (\(when)).")
        }
    }

    static func study(_ study: RoomHistory.Study) -> String {
        guard let co2 = study.meanCO2 else { return String(localized: "Studied \(duration(study.seconds))") }
        return String(localized: "Studied \(duration(study.seconds)), CO₂ averaging \(number(co2)) ppm")
    }
}

// MARK: - The picture

struct RoomHistoryChart: View {
    let model: RoomChartModel
    let hidden: Set<RoomLine>
    var height: CGFloat = 240
    /// False on Home, where the whole tile is one tap.
    var isInteractive = true

    @State private var fingerX: CGFloat?
    @State private var axis: ChartHoverMath.ScrubAxis = .undecided

    private static let labelHeight: CGFloat = 16
    private static let calloutWidth: CGFloat = 138

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                RoomPlot(model: model, hidden: hidden, labelHeight: Self.labelHeight)
                if isInteractive {
                    Color.clear
                        .contentShape(Rectangle())
                        // Simultaneous, so the page still scrolls when the drag turns out vertical.
                        .simultaneousGesture(scrub)
                        .onContinuousHover(coordinateSpace: .local) { phase in
                            switch phase {
                            case .active(let location): fingerX = location.x
                            case .ended: fingerX = nil
                            }
                        }
                    if let fingerX { reading(at: fingerX, size: geo.size) }
                }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Room chart: CO₂, light, humidity and temperature"))
        .accessibilityValue(Text(verbatim: RoomText.summary(model) ?? ""))
    }

    private var scrub: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if axis == .undecided { axis = ChartHoverMath.scrubAxis(translation: drag.translation) }
                fingerX = axis == .vertical ? nil : drag.location.x
            }
            .onEnded { _ in
                axis = .undecided
                fingerX = nil
            }
    }

    @ViewBuilder
    private func reading(at x: CGFloat, size: CGSize) -> some View {
        let span = Double(max(1, model.end - model.start))
        let share = Double(min(max(x, 0), size.width) / max(1, size.width))
        let date = RoomText.date(model.start).addingTimeInterval(share * span)
        let index = ChartHoverMath.nearestIndex(toDate: date, dates: model.dates)
        if let point = model.point(near: date, nearestIndex: index) {
            let px = CGFloat(Double(point.ts - model.start) / span) * size.width
            let shown = RoomLine.allCases.filter { !hidden.contains($0) }
            let plotHeight = size.height - Self.labelHeight
            Rectangle()
                .fill(TelosColor.textSecondary.opacity(0.7))
                .frame(width: TelosStroke.line, height: plotHeight)
                .position(x: px, y: plotHeight / 2)
                .allowsHitTesting(false)
            ForEach(shown) { line in
                if let value = line.value(point) {
                    Circle()
                        .fill(line.tint(at: value))
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(TelosColor.surface, lineWidth: 2))
                        .position(x: px, y: RoomPlot.y(line.scale.position(value), height: plotHeight))
                        .allowsHitTesting(false)
                }
            }
            callout(point, lines: shown)
                .position(ChartTooltipPlacement.pinnedTop(
                    anchorX: px, tooltipSize: CGSize(width: Self.calloutWidth, height: CGFloat(44 + shown.count * 17)),
                    in: size))
                .allowsHitTesting(false)
        }
    }

    private func callout(_ point: RoomHistory.Point, lines: [RoomLine]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: model.end - model.start > 90_000
                 ? RoomText.day(point.ts) + ", " + RoomText.time(point.ts) : RoomText.time(point.ts))
                .font(TelosType.caption.weight(.semibold))
                .foregroundStyle(TelosColor.textPrimary)
            ForEach(lines) { line in
                let value = line.value(point)
                HStack(spacing: TelosSpace.xs) {
                    Circle().fill(line.tint(at: value)).frame(width: 6, height: 6)
                    Text(verbatim: value.map { line.format($0) } ?? TelosType.absent)
                        .font(TelosType.numeralXS)
                        .foregroundStyle(TelosColor.textPrimary)
                    if line == .co2, model.bucket > DisplayHistory.roomStepSeconds, let top = point.co2Max {
                        Text(verbatim: "↑" + RoomText.number(top))
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textTertiary)
                    }
                }
            }
            if model.isStudying(at: point.ts) {
                Label { Text("Study time") } icon: { Image(systemName: "book.fill") }
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.focusInk)
            } else if model.isAsleep(at: point.ts) {
                Label { Text("Asleep") } icon: { Image(systemName: "moon.zzz.fill") }
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.restInk)
            }
        }
        .padding(.horizontal, TelosSpace.s)
        .padding(.vertical, TelosSpace.xs)
        .frame(width: Self.calloutWidth, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous).fill(TelosColor.surfaceRaised))
        .overlay(RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous)
            .stroke(TelosColor.lineStrong, lineWidth: TelosStroke.line))
    }
}

/// The static part: grid, bands, lines and time labels.
private struct RoomPlot: View {
    let model: RoomChartModel
    let hidden: Set<RoomLine>
    let labelHeight: CGFloat

    /// Heights 0…1 to points, with a little air above and below.
    static func y(_ position: Double, height: CGFloat) -> CGFloat {
        let inset: CGFloat = 6
        return height - inset - CGFloat(position) * (height - inset * 2)
    }

    var body: some View {
        Canvas { context, size in
            let plot = CGSize(width: size.width, height: size.height - labelHeight)
            drawGrid(&context, plot: plot)
            drawBands(&context, plot: plot)
            if !hidden.contains(.co2) {
                for stretch in model.co2Max {
                    context.stroke(path(stretch, plot: plot), with: co2Shading(plot, opacity: 0.55),
                                   style: StrokeStyle(lineWidth: TelosStroke.line, dash: [2, 3]))
                }
            }
            // CO₂ last, on top: it is the line the picture is mostly about.
            for line in RoomLine.allCases.reversed() where !hidden.contains(line) {
                let shading = line == .co2 ? co2Shading(plot, opacity: 1) : .color(line.tint)
                for stretch in model.lines[line] ?? [] { draw(stretch, shading, &context, plot: plot) }
            }
            drawSymbols(&context, plot: plot)
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(TelosColor.surfaceInset.opacity(0.45)).padding(.bottom, labelHeight))
    }

    private func x(_ ts: Int, _ width: CGFloat) -> CGFloat {
        CGFloat(Double(ts - model.start) / Double(max(1, model.end - model.start))) * width
    }

    private func path(_ stretch: RoomChartModel.Stretch, plot: CGSize) -> Path {
        Path { p in
            for (i, ts) in stretch.times.enumerated() {
                let at = CGPoint(x: x(ts, plot.width), y: Self.y(stretch.heights[i], height: plot.height))
                if i == 0 { p.move(to: at) } else { p.addLine(to: at) }
            }
        }
    }

    private func draw(_ stretch: RoomChartModel.Stretch, _ shading: GraphicsContext.Shading,
                      _ context: inout GraphicsContext, plot: CGSize) {
        if stretch.times.count == 1 {
            // A single reading between two gaps has no line to be part of.
            let at = CGPoint(x: x(stretch.times[0], plot.width), y: Self.y(stretch.heights[0], height: plot.height))
            context.fill(Path(ellipseIn: CGRect(x: at.x - 1.5, y: at.y - 1.5, width: 3, height: 3)), with: shading)
        } else {
            context.stroke(path(stretch, plot: plot), with: shading,
                           style: StrokeStyle(lineWidth: TelosStroke.strong, lineCap: .round, lineJoin: .round))
        }
    }

    /// Green, orange, red by height, with hard steps at 900 and 1,150 ppm.
    private func co2Shading(_ plot: CGSize, opacity: Double) -> GraphicsContext.Shading {
        let warm = RoomHistory.Scale.co2.position(900), high = RoomHistory.Scale.co2.position(1_150)
        let stops = [
            Gradient.Stop(color: RoomLine.co2Tint(400).opacity(opacity), location: 0),
            Gradient.Stop(color: RoomLine.co2Tint(400).opacity(opacity), location: warm),
            Gradient.Stop(color: RoomLine.co2Tint(1_000).opacity(opacity), location: warm),
            Gradient.Stop(color: RoomLine.co2Tint(1_000).opacity(opacity), location: high),
            Gradient.Stop(color: RoomLine.co2Tint(2_000).opacity(opacity), location: high),
            Gradient.Stop(color: RoomLine.co2Tint(2_000).opacity(opacity), location: 1),
        ]
        return .linearGradient(Gradient(stops: stops),
                               startPoint: CGPoint(x: 0, y: Self.y(0, height: plot.height)),
                               endPoint: CGPoint(x: 0, y: Self.y(1, height: plot.height)))
    }

    // MARK: Bands

    private func drawBands(_ context: inout GraphicsContext, plot: CGSize) {
        // Sleep under everything else.
        for span in model.sleeps {
            let band = rect(span, plot: plot)
            context.fill(Path(band), with: .color(TelosColor.rest.opacity(0.18)))
            edges(span, band, TelosColor.rest, &context, plot: plot)
        }
        // Breaks weaker than study: no edges, no symbol.
        for span in model.breaks {
            context.fill(Path(rect(span, plot: plot)), with: .color(TelosColor.focus.opacity(0.07)))
        }
        for span in model.studies {
            let band = rect(span, plot: plot)
            context.fill(Path(band), with: .color(TelosColor.focus.opacity(0.20)))
            edges(span, band, TelosColor.focus, &context, plot: plot)
        }
    }

    /// A solid line where a band starts, a dashed one where it ends.
    private func edges(_ span: RoomHistory.Span, _ band: CGRect, _ color: Color,
                       _ context: inout GraphicsContext, plot: CGSize) {
        guard band.width >= 6 else { return }
        if span.start >= model.start {
            context.stroke(vertical(band.minX, plot), with: .color(color.opacity(0.7)),
                           style: StrokeStyle(lineWidth: TelosStroke.line))
        }
        if span.end <= model.end {
            context.stroke(vertical(band.maxX, plot), with: .color(color.opacity(0.7)),
                           style: StrokeStyle(lineWidth: TelosStroke.line, dash: [3, 3]))
        }
    }

    /// A moon over sleep, a book over study, at the top and above the lines. Up to a week every band has one,
    /// however narrow; beyond that only a band wide enough for it. One that would cover another is left out.
    private func drawSymbols(_ context: inout GraphicsContext, plot: CGSize) {
        let spacing: CGFloat = 13
        let showsNarrow = model.end - model.start <= 8 * 86_400
        var taken: [CGFloat] = []
        func draw(_ spans: [RoomHistory.Span], _ name: String, _ ink: Color) {
            for span in spans {
                let band = rect(span, plot: plot)
                guard showsNarrow || band.width >= 14 else { continue }
                let at = min(max(band.midX, spacing / 2), max(spacing / 2, plot.width - spacing / 2))
                guard !taken.contains(where: { abs($0 - at) < spacing }) else { continue }
                taken.append(at)
                let symbol = Text(Image(systemName: name)).font(.system(size: 10, weight: .semibold))
                    .foregroundColor(ink)
                context.draw(symbol, at: CGPoint(x: at, y: 9))
            }
        }
        draw(model.sleeps, "moon.zzz.fill", TelosColor.restInk)
        draw(model.studies, "book.fill", TelosColor.focusInk)
    }

    private func rect(_ span: RoomHistory.Span, plot: CGSize) -> CGRect {
        let from = max(0, x(span.start, plot.width)), to = min(plot.width, x(span.end, plot.width))
        return CGRect(x: from, y: 0, width: max(1, to - from), height: plot.height)
    }

    private func vertical(_ x: CGFloat, _ plot: CGSize) -> Path {
        Path { p in
            p.move(to: CGPoint(x: x, y: 0))
            p.addLine(to: CGPoint(x: x, y: plot.height))
        }
    }

    // MARK: Grid and time labels

    private func drawGrid(_ context: inout GraphicsContext, plot: CGSize) {
        let ink = GraphicsContext.Shading.color(TelosColor.lineStrong)
        let style = StrokeStyle(lineWidth: TelosStroke.hair, dash: [1, 3])
        for step in 0...4 {
            let y = Self.y(Double(step) / 4, height: plot.height)
            context.stroke(Path { p in
                p.move(to: CGPoint(x: 0, y: y))
                p.addLine(to: CGPoint(x: plot.width, y: y))
            }, with: ink, style: style)
        }
        for tick in ticks(width: plot.width) {
            let px = x(tick.ts, plot.width)
            context.stroke(vertical(px, plot), with: ink, style: style)
            let label = context.resolve(Text(verbatim: tick.label).font(TelosType.scaleNumber)
                .foregroundColor(TelosColor.textTertiary))
            let half = label.measure(in: plot).width / 2
            guard px - half >= 0, px + half <= plot.width else { continue }
            context.draw(label, at: CGPoint(x: px, y: plot.height + labelHeight / 2 + 1))
        }
    }

    /// Round clock times or midnights, never more than fit.
    private func ticks(width: CGFloat) -> [(ts: Int, label: String)] {
        let calendar = Calendar.current
        let span = model.end - model.start
        let fits = max(2, Int(width / 62))
        var out: [(ts: Int, label: String)] = []
        let midnight = calendar.startOfDay(for: RoomText.date(model.start))
        if span <= 90_000 {
            let hours = [1, 2, 3, 4, 6].first { span / 3_600 / $0 <= fits } ?? 6
            var day = midnight
            while day.timeIntervalSince1970 <= Double(model.end) {
                for hour in stride(from: 0, to: 24, by: hours) {
                    // By the wall clock, so the labels stay on the hour across a clock change.
                    guard let at = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) else { continue }
                    let ts = Int(at.timeIntervalSince1970)
                    if ts >= model.start, ts <= model.end { out.append((ts, RoomText.time(ts))) }
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
                day = next
            }
        } else {
            let days = max(1, Int((Double(span) / 86_400 / Double(fits)).rounded(.up)))
            var day = midnight
            while day.timeIntervalSince1970 <= Double(model.end) {
                let ts = Int(day.timeIntervalSince1970)
                if ts >= model.start { out.append((ts, RoomText.day(ts))) }
                guard let next = calendar.date(byAdding: .day, value: days, to: day), next > day else { break }
                day = next
            }
        }
        return out
    }
}

// MARK: - The newest values

/// The four newest values with their unit and the time they were measured.
struct RoomNowRow: View {
    let sample: DisplayRoomSample

    var body: some View {
        VStack(alignment: .leading, spacing: TelosSpace.xs) {
            HStack(spacing: TelosSpace.s) {
                Text("Room")
                    .telosScale()
                    .textCase(.uppercase)
                    .foregroundStyle(TelosColor.textSecondary)
                Spacer(minLength: TelosSpace.s)
                Text(verbatim: stamp)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
            }
            HStack(spacing: 0) {
                ForEach(RoomLine.allCases) { line in
                    let value = line.value(sample)
                    HStack(spacing: TelosSpace.xs) {
                        Circle().fill(line.tint(at: value)).frame(width: 6, height: 6)
                        Text(verbatim: value.map { line.format($0) } ?? TelosType.absent)
                            .font(TelosType.numeralXS)
                            .foregroundStyle(TelosColor.textPrimary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: line.title + " " + (value.map { line.format($0) } ?? TelosType.absent)))
                }
            }
        }
    }

    /// The time, and the date once it is not from today.
    private var stamp: String {
        Calendar.current.isDateInToday(RoomText.date(sample.ts))
            ? RoomText.time(sample.ts) : RoomText.day(sample.ts) + ", " + RoomText.time(sample.ts)
    }
}

// MARK: - On Home

/// The display's part of Home: the newest values, the night (before noon) or the last 24 hours, one sentence.
/// Draws nothing until a display has delivered a reading, and brings its own gap above (use it in a stack
/// without spacing).
struct RoomHistoryTile: View {
    /// True where it stands alone and brings its own card; false inside the State card, under a hairline.
    var isFramed = false
    let onOpen: () -> Void

    @EnvironmentObject private var repo: Repository
    @AppStorage(RoomLine.hiddenKey) private var hiddenRaw = ""
    @State private var sample: DisplayRoomSample?
    @State private var model: RoomChartModel?
    @State private var seq = 0

    private struct LoadKey: Equatable {
        let seq: Int
        let refresh: Int
    }

    var body: some View {
        // The Group is there even without a reading, so the first one is noticed.
        Group {
            if let sample {
                if isFramed {
                    content(sample)
                        .padding(.vertical, TelosSpace.m)
                        .padding(.horizontal, TelosSpace.l)
                        .background(NoopPanelSurface(cornerRadius: TelosRadius.card, elevated: true))
                        .padding(.top, NoopMetrics.gap)
                } else {
                    VStack(alignment: .leading, spacing: TelosSpace.s) {
                        Rectangle()
                            .fill(TelosColor.line)
                            .frame(height: TelosStroke.hair)
                            .accessibilityHidden(true)
                        content(sample)
                    }
                    .padding(.top, TelosSpace.s)
                }
            } else {
                Color.clear.frame(height: 0)
            }
        }
        // The sleep bands come with the night's evaluation, not with the display's readings.
        .reloadTask(id: LoadKey(seq: seq, refresh: repo.refreshSeq)) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .displayHistoryStored).receive(on: DispatchQueue.main)) { _ in
            seq += 1
        }
    }

    private func content(_ sample: DisplayRoomSample) -> some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                RoomNowRow(sample: sample)
                if let model, !model.isEmpty {
                    HStack(spacing: TelosSpace.xs) {
                        Text(model.range == .night ? "Last night" : "Last 24 hours")
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textTertiary)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(TelosType.glyphDelta)
                            .foregroundStyle(TelosColor.textTertiary)
                            .accessibilityHidden(true)
                    }
                    RoomHistoryChart(model: model, hidden: RoomLine.hidden(hiddenRaw), height: 104, isInteractive: false)
                    if let line = sentence(model) {
                        Text(verbatim: line)
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens the room chart"))
    }

    /// The night's CO₂ in the morning; later today's study time, when there is any.
    private func sentence(_ model: RoomChartModel) -> String? {
        let today = Int(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
        if model.range == .day, let day = model.studyDays.first(where: { $0.day == today }) {
            return RoomText.study(day.study)
        }
        return RoomText.summary(model)
    }

    private func load() async {
        let newest = await RoomChartLoader.latest(repo: repo)
        var built: RoomChartModel?
        if newest != nil { built = await RoomChartLoader.model(.current(), repo: repo) }
        guard !Task.isCancelled else { return }
        sample = newest
        model = built
    }
}

// MARK: - Opened up

struct RoomHistoryView: View {
    @EnvironmentObject private var repo: Repository
    @AppStorage(RoomLine.hiddenKey) private var hiddenRaw = ""
    @State private var range = RoomRange.current()
    @State private var sample: DisplayRoomSample?
    @State private var model: RoomChartModel?
    @State private var didLoad = false
    @State private var seq = 0

    private struct LoadKey: Equatable {
        let range: RoomRange
        let seq: Int
        let refresh: Int
    }

    var body: some View {
        ScreenScaffold(title: "Room", subtitle: "Measured by your desk display", topBackground: liquidScaffoldSky()) {
            if let sample {
                StrandCard(padding: TelosSpace.l) { RoomNowRow(sample: sample) }
            }
            SegmentedPillControl(RoomRange.allCases, selection: $range, fillsAvailableWidth: true) { $0.label }
            chartCard
            if let model, !model.studyDays.isEmpty { studyCard(model) }
        }
        .reloadTask(id: LoadKey(range: range, seq: seq, refresh: repo.refreshSeq)) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .displayHistoryStored).receive(on: DispatchQueue.main)) { _ in
            seq += 1
        }
    }

    private func load() async {
        let wanted = range
        let newest = await RoomChartLoader.latest(repo: repo)
        let built = await RoomChartLoader.model(wanted, repo: repo)
        guard !Task.isCancelled else { return }
        sample = newest
        model = built
        didLoad = true
    }

    private var chartCard: some View {
        let hidden = RoomLine.hidden(hiddenRaw)
        return StrandCard(padding: TelosSpace.l) {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                if let model, !model.isEmpty {
                    RoomHistoryChart(model: model, hidden: hidden, height: 260)
                    if let line = RoomText.summary(model) {
                        Text(verbatim: line)
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(didLoad ? "No readings in this range" : "Loading…")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textTertiary)
                        .frame(maxWidth: .infinity, minHeight: 260)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: TelosSpace.s), GridItem(.flexible())],
                          spacing: TelosSpace.s) {
                    ForEach(RoomLine.allCases) { toggle($0, hidden: hidden) }
                }
                Text("Each line has its own fixed scale. Bands with a moon are sleep, violet bands with a book are study time; holes are times without a reading. From 7 days on, the dashed CO₂ line shows the highest values.")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func toggle(_ line: RoomLine, hidden: Set<RoomLine>) -> some View {
        let isOn = !hidden.contains(line)
        return Button {
            var next = hidden
            if isOn { next.insert(line) } else { next.remove(line) }
            hiddenRaw = RoomLine.raw(next)
            TelosHaptics.play(.select)
        } label: {
            HStack(spacing: TelosSpace.s) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(TelosType.glyphRow)
                    .foregroundStyle(isOn ? line.tint : TelosColor.textTertiary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: line.title)
                        .font(TelosType.footnote.weight(.semibold))
                        .foregroundStyle(isOn ? TelosColor.textPrimary : TelosColor.textTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(verbatim: line.scaleText)
                        .font(TelosType.caption)
                        .foregroundStyle(TelosColor.textTertiary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: TelosSpace.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func studyCard(_ model: RoomChartModel) -> some View {
        StrandCard(padding: TelosSpace.l) {
            VStack(alignment: .leading, spacing: TelosSpace.s) {
                Text("Study time")
                    .telosScale()
                    .textCase(.uppercase)
                    .foregroundStyle(TelosColor.textSecondary)
                ForEach(model.studyDays, id: \.day) { day in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: RoomText.weekday(day.day))
                            .font(TelosType.footnote.weight(.semibold))
                            .foregroundStyle(TelosColor.textPrimary)
                        Text(verbatim: RoomText.study(day.study))
                            .font(TelosType.footnote)
                            .foregroundStyle(TelosColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

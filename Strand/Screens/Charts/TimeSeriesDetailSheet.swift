import SwiftUI
import Charts
import StrandDesign

// TimeSeriesDetailSheet.swift — any chart, opened up.
//
// A chart on a card is a glance: the shape of a week in a strip a few points tall. It cannot say what
// happened on the ninth. So every chart in the app answers a TAP with this sheet: the same series, large,
// with a finger scrubber that names the day (or the time of day) and the figure under it.
//
// THE SERIES IS THE CARD'S OWN. The caller hands over what it already draws — this file never reads the
// database. `.chartDetail(…)` takes the series as an autoclosure, so nothing is built until the sheet opens.
//
// TAP TO OPEN, SCRUB INSIDE. A card chart sits in a scrolling page; it only claims a tap, never a drag, so
// the page keeps scrolling. The finger-drag lives in the sheet, where nothing else wants it.
//
// THE READOUT IS A REAL SAMPLE. The scrubber snaps to the nearest stored point; it never interpolates
// between two of them.
//
// REUSE: `TimeSeriesScrubChart` is the inner piece (sorted series in → scrubbable chart + callout out),
// for a screen that wants the chart without the sheet.

// MARK: - Series

/// One reading on a detail chart: when, and how much.
struct ChartSeriesPoint: Hashable, Sendable {
    let date: Date
    let value: Double

    init(date: Date, value: Double) {
        self.date = date
        self.value = value
    }

    /// A "yyyy-MM-dd" day key, placed at local noon so no DST shift moves it onto a neighbouring day.
    /// Nil for a key that does not parse.
    init?(dayKey: String, value: Double) {
        guard let d = ChartSeriesPoint.dayDate(dayKey) else { return nil }
        self.init(date: d, value: value)
    }

    /// A trend point exactly as dated (an intraday or locally dated series).
    init(_ p: TrendPoint) {
        self.init(date: p.date, value: p.value)
    }

    /// Trend points dated at UTC midnight (a "yyyy-MM-dd" parsed in UTC, as several screens store them),
    /// moved to local noon of the SAME calendar day — west of Greenwich the readout would otherwise name
    /// the day before.
    static func fromUTCDays(_ points: [TrendPoint]) -> [ChartSeriesPoint] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .current
        return points.compactMap { p -> ChartSeriesPoint? in
            let c = utc.dateComponents([.year, .month, .day], from: p.date)
            var local = DateComponents()
            local.year = c.year
            local.month = c.month
            local.day = c.day
            local.hour = 12
            guard let d = Calendar.current.date(from: local) else { return nil }
            return ChartSeriesPoint(date: d, value: p.value)
        }
    }

    /// Local noon of a "yyyy-MM-dd" key (extra characters after the day are ignored). Nil when unparseable.
    static func dayDate(_ key: String) -> Date? {
        let parts = key.prefix(10).split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        var c = DateComponents()
        c.year = y
        c.month = m
        c.day = d
        c.hour = 12
        return Calendar.current.date(from: c)
    }
}

/// How the x-axis reads out: a calendar day, or a time of day (an intraday curve).
enum ChartTimeScale: Sendable {
    case days
    case intraday
    /// A live trace of a few minutes: the readout carries seconds.
    case seconds
    /// Readings minutes apart across several days: the readout carries the day and the time.
    case timestamps
}

/// Everything the detail sheet needs: the series plus how to say its numbers.
struct ChartDetailSpec {
    var title: Text
    var series: [ChartSeriesPoint]
    var unit: String = ""
    var decimals: Int = 0
    var format: ((Double) -> String)? = nil
    /// A target or personal baseline, drawn as a dashed rule. Nil draws none.
    var target: Double? = nil
    var tint: Color = TelosColor.mint
    var scale: ChartTimeScale = .days

    /// The value as the readout says it: the caller's formatter, else a locale number plus the unit.
    func formatted(_ v: Double) -> String {
        if let format { return format(v) }
        let n = v.formatted(.number.precision(.fractionLength(decimals)).locale(AppLanguage.activeLocale))
        return unit.isEmpty ? n : "\(n) \(unit)"
    }
}

// MARK: - Ranges

/// The ranges offered, matching the app's other daily charts.
enum ChartDetailRange: Int, CaseIterable, Identifiable, Hashable {
    case week = 7
    case month = 30
    case quarter = 90
    case year = 365
    case all = 0

    var id: Int { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .week: return "7d"
        case .month: return "30d"
        case .quarter: return "90d"
        case .year: return "1Y"
        case .all: return "All"
        }
    }

    /// The ranges worth offering for a series spanning `spanDays`: only those that actually cut something
    /// off, plus "All". Empty when nothing would — the control is then not drawn at all.
    static func offered(spanDays: Double) -> [ChartDetailRange] {
        let cuts = [ChartDetailRange.week, .month, .quarter, .year].filter { Double($0.rawValue) < spanDays }
        return cuts.isEmpty ? [] : cuts + [.all]
    }
}

// MARK: - The sheet

struct TimeSeriesDetailSheet: View {
    let spec: ChartDetailSpec
    /// Ascending by date, sorted once here.
    private let points: [ChartSeriesPoint]
    private let offered: [ChartDetailRange]

    @Environment(\.dismiss) private var dismiss
    @State private var range: ChartDetailRange

    init(spec: ChartDetailSpec) {
        self.spec = spec
        let sorted = spec.series.filter { $0.value.isFinite }.sorted { $0.date < $1.date }
        self.points = sorted
        var spanDays: Double = 0
        if let first = sorted.first, let last = sorted.last {
            spanDays = last.date.timeIntervalSince(first.date) / 86_400
        }
        let offered = spec.scale == .days ? ChartDetailRange.offered(spanDays: spanDays) : []
        self.offered = offered
        // The whole course by default; a long history opens on its last year.
        _range = State(initialValue: (spanDays > 400 && offered.contains(.year)) ? .year : .all)
    }

    /// The points inside the chosen range, counted back from the newest reading (not from today, so a
    /// series that stopped a while ago still shows its last stretch).
    private var visible: [ChartSeriesPoint] {
        guard range != .all, let last = points.last,
              let cutoff = Calendar.current.date(byAdding: .day, value: -range.rawValue, to: last.date)
        else { return points }
        return points.filter { $0.date >= cutoff }
    }

    var body: some View {
        let shown = visible
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: TelosSpace.m) {
                    if points.isEmpty {
                        emptyState
                    } else {
                        if !offered.isEmpty {
                            Picker("", selection: $range) {
                                ForEach(offered) { r in Text(r.label).tag(r) }
                            }
                            .pickerStyle(.segmented)
                        }

                        StrandCard {
                            TimeSeriesScrubChart(points: shown, tint: spec.tint, target: spec.target,
                                                 scale: spec.scale, format: spec.formatted)
                                // A new range is a new chart: the finger's last pick does not carry over.
                                .id(range)
                        }

                        statsRow(shown)
                        spanLine(shown)
                    }
                }
                .padding(TelosSpace.pageGutter)
            }
            .background(TelosColor.canvas.ignoresSafeArea())
            .navigationTitle(spec.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .chartDetailPresentation()
    }

    // MARK: Pieces

    private var emptyState: some View {
        VStack(spacing: TelosSpace.s) {
            Image(systemName: "chart.xyaxis.line")
                .font(TelosType.glyphEmpty)
                .foregroundStyle(TelosColor.textTertiary)
            Text("No data")
                .font(TelosType.headline)
                .foregroundStyle(TelosColor.textPrimary)
            Text("Not enough data yet")
                .font(TelosType.footnote)
                .foregroundStyle(TelosColor.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, TelosSpace.xxxl)
    }

    /// Low / mean / high of what is on screen — the visible range, not the whole history.
    private func statsRow(_ shown: [ChartSeriesPoint]) -> some View {
        let values = shown.map(\.value)
        let lo = values.min() ?? 0
        let hi = values.max() ?? 0
        let mean = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        return HStack(spacing: TelosSpace.s) {
            statCell("Min", values.isEmpty ? TelosType.absent : spec.formatted(lo))
            statCell("Avg", values.isEmpty ? TelosType.absent : spec.formatted(mean))
            statCell("Max", values.isEmpty ? TelosType.absent : spec.formatted(hi))
        }
    }

    private func statCell(_ label: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: TelosSpace.xxs) {
            Text(label)
                .font(TelosType.label)
                .foregroundStyle(TelosColor.textTertiary)
            Text(verbatim: value)
                .font(TelosType.numeralS)
                .foregroundStyle(TelosColor.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(TelosSpace.m)
        .frostedCardSurface()
    }

    /// The first and last reading on screen, so the range is named in dates and not only in a chip.
    @ViewBuilder
    private func spanLine(_ shown: [ChartSeriesPoint]) -> some View {
        if let first = shown.first, let last = shown.last, shown.count > 1 {
            Text(verbatim: "\(TimeSeriesScrubChart.dateLabel(first.date, scale: spec.scale)) \u{2013} \(TimeSeriesScrubChart.dateLabel(last.date, scale: spec.scale))")
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textTertiary)
        }
    }
}

// MARK: - The inner chart (reusable)

/// A large line chart of a series with a finger scrubber: a vertical rule on the nearest real sample and
/// a callout above the plot with its date (or time of day) and value. Light haptic on every snap.
struct TimeSeriesScrubChart: View {
    /// Any order; sorted here.
    let points: [ChartSeriesPoint]
    var tint: Color = TelosColor.mint
    var target: Double? = nil
    var scale: ChartTimeScale = .days
    var height: CGFloat = 240
    var format: (Double) -> String

    /// Index into `plotted` under the finger. Nil before the first touch.
    @State private var selectedIndex: Int?
    /// The selected sample's x, chart-local — the callout row above shares the chart's width and origin.
    @State private var selectedX: CGFloat?

    init(points: [ChartSeriesPoint], tint: Color = TelosColor.mint, target: Double? = nil,
         scale: ChartTimeScale = .days, height: CGFloat = 240,
         format: @escaping (Double) -> String) {
        let sorted = points.filter { $0.value.isFinite }.sorted { $0.date < $1.date }
        self.points = sorted
        self.plotted = TimeSeriesScrubChart.thinned(sorted, limit: 720)
        self.tint = tint
        self.target = target
        self.scale = scale
        self.height = height
        self.format = format
    }

    /// What the marks draw: every sample up to the limit, else the min and max of each bucket — real
    /// samples, never averages, so the scrubber still reads out a stored value.
    private let plotted: [ChartSeriesPoint]

    var body: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            callout
                .frame(height: 40)
            if plotted.isEmpty {
                Text("No data")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: height)
            } else {
                chart
                    .frame(height: height)
            }
        }
    }

    // MARK: Callout

    private var callout: some View {
        GeometryReader { geo in
            if let i = selectedIndex, i < plotted.count {
                bubble(plotted[i], active: true)
                    .fixedSize()
                    .position(x: Self.clampedX(selectedX ?? geo.size.width / 2, width: geo.size.width),
                              y: geo.size.height / 2)
            } else if let last = plotted.last {
                // Before a touch: the newest reading, resting at the leading edge.
                bubble(last, active: false)
                    .fixedSize()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
    }

    private func bubble(_ p: ChartSeriesPoint, active: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
            Text(verbatim: format(p.value))
                .font(TelosType.headline.monospacedDigit())
                .foregroundStyle(TelosColor.textPrimary)
            Text(verbatim: Self.dateLabel(p.date, scale: scale))
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textSecondary)
        }
        .padding(.horizontal, TelosSpace.s)
        .padding(.vertical, TelosSpace.xs)
        .background(
            RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous)
                .fill(TelosColor.surfaceRaised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous)
                .stroke(active ? tint.opacity(0.6) : TelosColor.line, lineWidth: TelosStroke.line)
        )
    }

    /// Keep the callout's centre far enough in that a typical bubble never runs off either edge.
    static func clampedX(_ x: CGFloat, width: CGFloat) -> CGFloat {
        let half: CGFloat = 80
        guard width > half * 2 else { return width / 2 }
        return min(max(x, half), width - half)
    }

    // MARK: Chart

    private var chart: some View {
        let domain = yDomain
        let floor = domain.lowerBound
        let pts = plotted
        let showsPoints = pts.count <= 40
        return Chart {
            if let target {
                RuleMark(y: .value("Target", target))
                    .foregroundStyle(TelosColor.textTertiary)
                    .lineStyle(StrokeStyle(lineWidth: TelosStroke.line, dash: [4, 4]))
            }
            ForEach(pts.indices, id: \.self) { i in
                AreaMark(x: .value("Time", pts[i].date),
                         yStart: .value("Floor", floor),
                         yEnd: .value("Value", pts[i].value))
                    .foregroundStyle(areaFill)
            }
            ForEach(pts.indices, id: \.self) { i in
                LineMark(x: .value("Time", pts[i].date), y: .value("Value", pts[i].value))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: TelosStroke.data, lineCap: .round, lineJoin: .round))
            }
            if showsPoints {
                ForEach(pts.indices, id: \.self) { i in
                    PointMark(x: .value("Time", pts[i].date), y: .value("Value", pts[i].value))
                        .symbolSize(18)
                        .foregroundStyle(tint)
                }
            }
            if let i = selectedIndex, i < pts.count {
                RuleMark(x: .value("Selected", pts[i].date))
                    .foregroundStyle(TelosColor.textSecondary)
                    .lineStyle(StrokeStyle(lineWidth: TelosStroke.line))
                PointMark(x: .value("Selected", pts[i].date), y: .value("Value", pts[i].value))
                    .symbolSize(80)
                    .foregroundStyle(tint)
            }
        }
        .chartYScale(domain: domain)
        .chartXScale(domain: xDomain)
        .chartPlotStyle { plotArea in
            plotArea
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(TelosColor.surfaceInset.opacity(0.45))
                )
                .clipped()
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: TelosStroke.hair, dash: [1, 3]))
                    .foregroundStyle(TelosColor.lineStrong)
                AxisValueLabel()
                    .foregroundStyle(TelosColor.textTertiary)
                    .font(TelosType.scaleNumber)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: TelosStroke.hair, dash: [1, 3]))
                    .foregroundStyle(TelosColor.lineStrong)
                AxisValueLabel()
                    .foregroundStyle(TelosColor.textTertiary)
                    .font(TelosType.scaleNumber)
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    // Zero distance: a touch picks a point at once, a drag walks it. The sheet's scroll
                    // view still scrolls from anywhere outside the plot.
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in select(atX: drag.location.x, proxy: proxy, geo: geo) }
                    )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: a11ySummary))
    }

    private var areaFill: LinearGradient {
        LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0)], startPoint: .top, endPoint: .bottom)
    }

    /// Snap the finger's x to the nearest real sample; tick once per new sample.
    private func select(atX x: CGFloat, proxy: ChartProxy, geo: GeometryProxy) {
        guard !plotted.isEmpty else { return }
        let plot = proxy.plotRectCompat(in: geo)
        guard let date: Date = proxy.value(atX: x - plot.minX) else { return }
        let i = Self.nearestIndex(to: date, in: plotted)
        let snappedX = proxy.position(forX: plotted[i].date).map { $0 + plot.minX } ?? x
        let changed = i != selectedIndex
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            selectedIndex = i
            selectedX = snappedX
        }
        if changed { TelosHaptics.play(.select) }
    }

    private var yDomain: ClosedRange<Double> {
        let values = plotted.map(\.value)
        var lo = values.min() ?? 0
        var hi = values.max() ?? 1
        if let target {
            lo = min(lo, target)
            hi = max(hi, target)
        }
        if hi - lo < 0.000_1 {
            let pad = max(abs(hi) * 0.1, 1)
            return (lo - pad)...(hi + pad)
        }
        let pad = (hi - lo) * 0.12
        // Never invent a negative floor under a series that cannot go below zero.
        let floor = (lo >= 0 && lo - pad < 0) ? 0 : lo - pad
        return floor...(hi + pad)
    }

    private var xDomain: ClosedRange<Date> {
        guard let first = plotted.first, let last = plotted.last else {
            let now = Date()
            return now.addingTimeInterval(-86_400)...now
        }
        if last.date > first.date { return first.date...last.date }
        // A single reading: give it a little room either side.
        let pad: TimeInterval = scale == .days ? 43_200 : 1_800
        return first.date.addingTimeInterval(-pad)...last.date.addingTimeInterval(pad)
    }

    private var a11ySummary: String {
        let values = plotted.map(\.value)
        guard let lo = values.min(), let hi = values.max(), let last = plotted.last else { return "" }
        return "\(format(lo)) \u{2013} \(format(hi)), \(format(last.value)), \(Self.dateLabel(last.date, scale: scale))"
    }

    // MARK: Pure helpers

    /// Index of the sample nearest `date`. `pts` must be ascending and non-empty.
    static func nearestIndex(to date: Date, in pts: [ChartSeriesPoint]) -> Int {
        var lo = 0
        var hi = pts.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if pts[mid].date < date { lo = mid + 1 } else { hi = mid }
        }
        if lo > 0, abs(pts[lo - 1].date.timeIntervalSince(date)) <= abs(pts[lo].date.timeIntervalSince(date)) {
            return lo - 1
        }
        return lo
    }

    /// German-style short labels in the app's language: "Fr., 12. Dez." for a day, "14:05" for a time.
    static func dateLabel(_ date: Date, scale: ChartTimeScale) -> String {
        let locale = AppLanguage.activeLocale
        switch scale {
        case .days:
            return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).locale(locale))
        case .intraday:
            return date.formatted(.dateTime.hour().minute().locale(locale))
        case .seconds:
            return date.formatted(.dateTime.hour().minute().second().locale(locale))
        case .timestamps:
            return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute().locale(locale))
        }
    }

    /// Up to `limit` samples unchanged; beyond it, the lowest and highest real sample of each bucket, in
    /// time order — the line keeps its peaks and troughs with far fewer marks.
    static func thinned(_ pts: [ChartSeriesPoint], limit: Int) -> [ChartSeriesPoint] {
        guard pts.count > limit, limit >= 4 else { return pts }
        let buckets = limit / 2
        let size = Int((Double(pts.count) / Double(buckets)).rounded(.up))
        var out: [ChartSeriesPoint] = []
        out.reserveCapacity(buckets * 2)
        var start = 0
        while start < pts.count {
            let end = min(start + size, pts.count)
            var minI = start
            var maxI = start
            for j in start..<end {
                if pts[j].value < pts[minI].value { minI = j }
                if pts[j].value > pts[maxI].value { maxI = j }
            }
            if minI == maxI {
                out.append(pts[minI])
            } else {
                out.append(pts[min(minI, maxI)])
                out.append(pts[max(minI, maxI)])
            }
            start = end
        }
        return out
    }
}

// MARK: - Presentation

private extension View {
    /// Half height first with the app visible behind (iOS); a sensible window on macOS, which ignores detents.
    @ViewBuilder
    func chartDetailPresentation() -> some View {
        #if os(iOS)
        self.presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(TelosColor.canvas)
        #else
        self.frame(minWidth: 520, minHeight: 560)
        #endif
    }
}

// MARK: - The modifier

private struct ChartDetailEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// False inside a card that is already a `NavigationLink` (a hosted mirror on Home): the tap belongs to
    /// the link, whose destination carries the same chart with its own detail.
    var chartDetailEnabled: Bool {
        get { self[ChartDetailEnabledKey.self] }
        set { self[ChartDetailEnabledKey.self] = newValue }
    }
}

/// Makes any chart view tappable: a small corner glyph says so, and a tap opens the detail sheet.
/// Claims only a tap — never a drag — so a chart inside a scrolling page leaves the page scrolling.
struct ChartDetailModifier: ViewModifier {
    let title: Text
    let unit: String
    let decimals: Int
    let format: ((Double) -> String)?
    let target: Double?
    let tint: Color
    let scale: ChartTimeScale
    let showsAffordance: Bool
    /// Built only when the sheet opens.
    let series: () -> [ChartSeriesPoint]

    @State private var presented = false
    @Environment(\.chartDetailEnabled) private var enabled

    @ViewBuilder
    func body(content: Content) -> some View {
        if !enabled {
            content
        } else {
            tappable(content)
        }
    }

    private func tappable(_ content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if showsAffordance {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(TelosColor.textTertiary.opacity(0.7))
                        .padding(TelosSpace.xxs)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { presented = true }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: Text("History")) { presented = true }
            .sheet(isPresented: $presented) {
                TimeSeriesDetailSheet(spec: ChartDetailSpec(
                    title: title, series: series(), unit: unit, decimals: decimals, format: format,
                    target: target, tint: tint, scale: scale))
            }
    }
}

extension View {
    /// Tap this chart to open its series in the large scrubbable detail sheet.
    /// - Parameters:
    ///   - unit: appended to the default number format ("ms", "bpm"). Ignored when `format` is given.
    ///   - decimals: fraction digits of the default number format.
    ///   - format: the full value formatter, when a unit-suffixed number is not enough (durations, %).
    ///   - target: a goal or baseline drawn as a dashed rule.
    ///   - scale: `.intraday` reads the scrubber out as a time of day instead of a date.
    ///   - series: what the chart already draws. Evaluated only when the sheet opens.
    func chartDetail(title: LocalizedStringKey,
                     unit: String = "",
                     decimals: Int = 0,
                     format: ((Double) -> String)? = nil,
                     target: Double? = nil,
                     tint: Color = TelosColor.mint,
                     scale: ChartTimeScale = .days,
                     showsAffordance: Bool = true,
                     series: @autoclosure @escaping () -> [ChartSeriesPoint]) -> some View {
        modifier(ChartDetailModifier(title: Text(title), unit: unit, decimals: decimals, format: format,
                                     target: target, tint: tint, scale: scale,
                                     showsAffordance: showsAffordance, series: series))
    }

    /// As above, with a title that is already a `Text` (a runtime string: `Text(verbatim:)` / `Text(name)`).
    func chartDetail(title: Text,
                     unit: String = "",
                     decimals: Int = 0,
                     format: ((Double) -> String)? = nil,
                     target: Double? = nil,
                     tint: Color = TelosColor.mint,
                     scale: ChartTimeScale = .days,
                     showsAffordance: Bool = true,
                     series: @autoclosure @escaping () -> [ChartSeriesPoint]) -> some View {
        modifier(ChartDetailModifier(title: title, unit: unit, decimals: decimals, format: format,
                                     target: target, tint: tint, scale: scale,
                                     showsAffordance: showsAffordance, series: series))
    }
}

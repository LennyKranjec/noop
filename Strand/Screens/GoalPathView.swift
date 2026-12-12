import SwiftUI
import StrandAnalytics
import StrandDesign

// GoalPathView.swift — the way from today to ONE goal: where the figure is now, how it has moved, its trend with the
// standard deviation around it, the projection, and the distance left. Every goal gets its own, on the Goals screen
// and in the Level sheet, so no goal is only a line of text.
//
// THE TIME AXIS ENDS AT THE GOAL. It runs from the first weekly value to the goal's date, whatever the projection's
// own horizon is. Where the projection stops being informative it simply ends; the goal is still drawn.
//
// NOTHING IS COMPUTED HERE. The weekly values, the fit and the bands come from `ProjectionSource`, the distance from
// `GoalAssessment`. Cost: one static Canvas, redrawn when its inputs change.

/// The figures a goal's chart is drawn from. Pure, so the axis and the distance are testable.
struct GoalPath: Equatable {
    /// Weekly medians as (weeks relative to TODAY, value), each in the middle of its week, oldest first.
    let points: [CGPoint]
    /// Every single reading over the same span as (weeks relative to today, value), oldest first: the very values
    /// the Level sheet's timeline draws, so the two charts can be read against each other (owner, 2026-12).
    let daily: [CGPoint]
    /// Chart x (0 = today) = projection week x (0 = this week) + `shift`. The weekly fit and the projection
    /// bands count weeks from this Monday; the chart counts from today, the same origin as the goal's date.
    let shift: Double
    let now: Double?
    let target: Double
    /// Weeks from now to the goal's date, never below 0.
    let targetWeeks: Double

    init(history: [WeeklyValue], daily: [DatedValue] = [], currentWeek: String, now: Double?, target: Double,
         targetDate: String, today: String) {
        // This Monday lies 0…6 days before today; a week's median stands for its middle, three days on.
        let s = (ProjectionEngine.weeksBetween(today, currentWeek) ?? 0) + 3.0 / 7.0
        shift = s
        let weekly: [CGPoint] = history.compactMap { w in
            guard w.value.isFinite, let x = ProjectionEngine.weeksAhead(of: w.weekStart, currentWeek: currentWeek)
            else { return nil }
            return CGPoint(x: Double(x) + s, y: w.value)
        }
        .sorted { $0.x < $1.x }
        points = weekly
        // From the first week's Monday (or twelve weeks back without one) up to today.
        let from = (weekly.first.map { Double($0.x) - 3.0 / 7.0 } ?? -12) - 1e-9   // a hair of slack for the float sums
        self.daily = daily.compactMap { d -> CGPoint? in
            guard d.value.isFinite, let x = ProjectionEngine.weeksBetween(today, d.day), x <= 0, x >= from
            else { return nil }
            return CGPoint(x: x, y: d.value)
        }
        .sorted { $0.x < $1.x }
        self.now = now
        self.target = target
        targetWeeks = max(0, ProjectionEngine.weeksBetween(today, targetDate) ?? 0)
    }

    /// Signed distance from now to the goal, nil without a current reading.
    var distance: Double? { now.map { target - $0 } }

    /// The time axis, in weeks relative to now: from the oldest value to the goal.
    var xRange: ClosedRange<Double> {
        let lo = min(points.first.map { Double($0.x) } ?? -1, daily.first.map { Double($0.x) } ?? -1, -1)
        return lo...max(targetWeeks, 1)
    }
}

struct GoalPathView: View {
    let assessment: GoalAssessment
    @ObservedObject var source: ProjectionSource
    let today: String
    var showsTitle = true

    var body: some View {
        let m = assessment.goal.metric
        let trend = source.trend(m)
        let projection = trend.projection
        let week = projection?.currentWeek ?? ProjectionEngine.monday(of: today) ?? today
        // "NOW" IS NOW (owner, 2026-12): the Level and its parts read the live figure, a night-by-night metric its
        // newest reading. Only a weekly-only metric (minutes per week, steps, wake spread) falls back to the last
        // complete week, and then it says so.
        let reading = source.currentIsLive(m) ? nil : source.latest(m)
        let nowValue = source.currentIsLive(m) ? source.current(m)?.value
            : (reading?.value ?? assessment.current ?? source.current(m)?.value)
        // A Level still waiting for today's night is the last scored day's, not today's.
        let levelPending = LevelBarModel.shared.trend?.pendingToday == true
        let nowLabel = (source.currentIsLive(m) && !levelPending) || reading?.day == today ? "Heute"
            : (reading != nil || source.currentIsLive(m) ? "Zuletzt" : "Letzte Woche")
        let path = GoalPath(history: Array((source.weekly[m.id] ?? []).suffix(12)),
                            daily: source.recentDaily[m.id] ?? [], currentWeek: week,
                            now: nowValue,
                            target: assessment.goal.target, targetDate: assessment.goal.targetDate, today: today)
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            if showsTitle {
                HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
                    Text(m.displayName)
                        .font(TelosType.subhead.weight(.semibold))
                        .foregroundStyle(TelosColor.textPrimary)
                    Spacer(minLength: TelosSpace.s)
                    Text(verbatim: assessment.goal.targetDate)
                        .font(TelosType.scaleNumber)
                        .foregroundStyle(TelosColor.textTertiary)
                }
            }
            HStack(spacing: TelosSpace.s) {
                figure(nowLabel, path.now.map { m.formatWithUnit($0) } ?? TelosType.absent)
                figure("Ziel", m.formatWithUnit(path.target))
                figure("Abstand", path.distance.map { ($0 >= 0 ? "+" : "−") + m.formatWithUnit(abs($0)) } ?? TelosType.absent)
                figure("Noch", "\(Int(path.targetWeeks.rounded(.up))) Wo.")
            }
            GoalPathChart(metric: m, path: path, fit: projection?.fit, bands: projection?.bands ?? [],
                          tint: LookAheadStyle.tint(m))
                .frame(height: 132)
                // Tap: every reading in hand (each day, else each week's median), against the goal.
                .chartDetail(title: Text(verbatim: m.displayName), format: { m.formatWithUnit($0) },
                             target: assessment.goal.target, tint: LookAheadStyle.tint(m),
                             series: GoalPathView.detailSeries(daily: source.recentDaily[m.id] ?? [],
                                                               weekly: source.weekly[m.id] ?? []))
            Text(verbatim: (path.daily.isEmpty ? "" : "Dünn: jeder Tag · ")
                 + "Dick: Median je abgeschlossener Woche · großer Punkt: "
                 + (nowLabel == "Heute" ? "heute" : (nowLabel == "Letzte Woche" ? "letzte Woche" : "letzter Wert")))
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textTertiary)
            if let fit = projection?.fit {
                Text(verbatim: trendText(fit, m))
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let reason = trend.abstention?.text {
                Text(verbatim: reason)
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The tap-through chart's series: the single readings when there are any, else the weekly medians
    /// (each at its Monday). Built only when the detail opens.
    static func detailSeries(daily: [DatedValue], weekly: [WeeklyValue]) -> [ChartSeriesPoint] {
        let days = daily.compactMap { ChartSeriesPoint(dayKey: $0.day, value: $0.value) }
        if days.count >= 2 { return days }
        return weekly.compactMap { ChartSeriesPoint(dayKey: $0.weekStart, value: $0.value) }
    }

    /// "Trend +0,4 pro Woche · Standardabweichung ±1,2", or that the trend cannot be told apart from noise.
    private func trendText(_ fit: TrendFit, _ m: ProjectionMetricID) -> String {
        let spread = " · Standardabweichung ±" + m.formatWithUnit(fit.sigma)
        guard fit.significant else { return "Trend nicht eindeutig" + spread }
        let sign = fit.slopePerWeek >= 0 ? "+" : "−"
        return "Trend " + sign + m.formatWithUnit(abs(fit.slopePerWeek)) + " pro Woche" + spread
    }

    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textTertiary)
            Text(verbatim: value)
                .font(TelosType.numeralXS)
                .foregroundStyle(TelosColor.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// History, trend ± standard deviation, projection and goal on one axis that ends at the goal.
private struct GoalPathChart: View {
    let metric: ProjectionMetricID
    let path: GoalPath
    let fit: TrendFit?
    let bands: [ProjectionBand]
    let tint: Color

    var body: some View {
        Canvas { ctx, size in draw(&ctx, size) }
    }

    /// The fit at chart x (weeks from today); the fit itself counts weeks from this Monday's week.
    private func line(_ f: TrendFit, _ x: Double) -> Double {
        let w = x - path.shift
        return f.significant ? f.interceptAtCurrentWeek + f.slopePerWeek * w : f.flatLevel
    }

    /// A projection band's place on the chart's axis.
    private func bandX(_ b: ProjectionBand) -> Double { Double(b.weeksAhead) + path.shift }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize) {
        let xr = path.xRange
        let shown = bands.filter { bandX($0) > 0 && bandX($0) <= xr.upperBound }.sorted { $0.weeksAhead < $1.weeksAhead }
        var ys: [Double] = path.points.map { Double($0.y) } + path.daily.map { Double($0.y) } + [path.target]
        if let now = path.now { ys.append(now) }
        for b in shown { ys += [b.low, b.high] }
        if let f = fit {
            for x in [xr.lowerBound, 0] { ys += [line(f, x) - f.sigma, line(f, x) + f.sigma] }
        }
        guard let lo = ys.min(), let hi = ys.max() else { return }
        let pad = max((hi - lo) * 0.12, 1e-6)
        let yMin = lo - pad, yMax = hi + pad
        let plotH = size.height - 14
        func px(_ x: Double) -> CGFloat { CGFloat((x - xr.lowerBound) / (xr.upperBound - xr.lowerBound)) * (size.width - 8) + 2 }
        func py(_ y: Double) -> CGFloat { plotH - CGFloat((y - yMin) / (yMax - yMin)) * plotH }

        // THE Y AXIS (owner, 2026-12): three dotted lines with their values at the left edge.
        for i in 1...3 {
            let v = yMin + (yMax - yMin) * Double(i) / 4
            var g = Path()
            g.move(to: CGPoint(x: 0, y: py(v)))
            g.addLine(to: CGPoint(x: size.width, y: py(v)))
            ctx.stroke(g, with: .color(TelosColor.lineSoft), style: StrokeStyle(lineWidth: TelosStroke.hair, dash: [1, 3]))
            ctx.draw(Text(verbatim: metric.format(v)).font(TelosType.scaleNumber).foregroundColor(TelosColor.textTertiary),
                     at: CGPoint(x: 2, y: py(v) - 1), anchor: .bottomLeading)
        }
        ctx.draw(Text(verbatim: metric.format(path.target)).font(TelosType.scaleNumber).foregroundColor(TelosColor.mint),
                 at: CGPoint(x: size.width - 2, y: py(path.target) - 2), anchor: .bottomTrailing)

        // The goal's level across the whole width, and the two dates on the axis.
        var goal = Path()
        goal.move(to: CGPoint(x: 0, y: py(path.target)))
        goal.addLine(to: CGPoint(x: size.width, y: py(path.target)))
        ctx.stroke(goal, with: .color(TelosColor.mint.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        var now = Path()
        now.move(to: CGPoint(x: px(0), y: 0))
        now.addLine(to: CGPoint(x: px(0), y: plotH))
        ctx.stroke(now, with: .color(TelosColor.lineStrong), lineWidth: 1)
        func axis(_ text: String, _ x: CGFloat, _ anchor: UnitPoint) {
            ctx.draw(Text(verbatim: text).font(TelosType.scaleNumber).foregroundColor(TelosColor.textTertiary),
                     at: CGPoint(x: x, y: size.height), anchor: anchor)
        }
        axis("heute", px(0), px(0) > size.width - 60 ? .bottomTrailing : .bottom)
        if px(xr.upperBound) - px(0) > 70 { axis("Ziel", size.width, .bottomTrailing) }

        // The past: the trend line with one standard deviation either side.
        if let f = fit {
            let x0 = xr.lowerBound
            var area = Path()
            area.move(to: CGPoint(x: px(x0), y: py(line(f, x0) + f.sigma)))
            area.addLine(to: CGPoint(x: px(0), y: py(line(f, 0) + f.sigma)))
            area.addLine(to: CGPoint(x: px(0), y: py(line(f, 0) - f.sigma)))
            area.addLine(to: CGPoint(x: px(x0), y: py(line(f, x0) - f.sigma)))
            area.closeSubpath()
            ctx.fill(area, with: .color(tint.opacity(0.14)))
            var l = Path()
            l.move(to: CGPoint(x: px(x0), y: py(line(f, x0))))
            l.addLine(to: CGPoint(x: px(0), y: py(line(f, 0))))
            ctx.stroke(l, with: .color(tint), lineWidth: 1.5)
        }
        // The future, as far as the projection carries.
        if !shown.isEmpty {
            let start = fit.map { line($0, 0) } ?? path.now ?? shown[0].center
            var area = Path()
            area.move(to: CGPoint(x: px(0), y: py(start)))
            for b in shown { area.addLine(to: CGPoint(x: px(bandX(b)), y: py(b.high))) }
            for b in shown.reversed() { area.addLine(to: CGPoint(x: px(bandX(b)), y: py(b.low))) }
            area.closeSubpath()
            ctx.fill(area, with: .color(LookAheadStyle.trend.opacity(0.18)))
            var centre = Path()
            centre.move(to: CGPoint(x: px(0), y: py(start)))
            for b in shown { centre.addLine(to: CGPoint(x: px(bandX(b)), y: py(b.center))) }
            ctx.stroke(centre, with: .color(LookAheadStyle.trend), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
        }
        // EVERY DAY, thin and faint under the weeks: the same values as the Level sheet's timeline.
        if path.daily.count > 1 {
            var days = Path()
            for (i, p) in path.daily.enumerated() {
                let c = CGPoint(x: px(Double(p.x)), y: py(Double(p.y)))
                if i == 0 { days.move(to: c) } else { days.addLine(to: c) }
            }
            ctx.stroke(days, with: .color(tint.opacity(0.35)),
                       style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
        }
        // THE WEEKS AS ONE LINE (owner, 2026-12): loose dots read as noise; joined they read as a course.
        if path.points.count > 1 {
            var course = Path()
            for (i, p) in path.points.enumerated() {
                let c = CGPoint(x: px(Double(p.x)), y: py(Double(p.y)))
                if i == 0 { course.move(to: c) } else { course.addLine(to: c) }
            }
            ctx.stroke(course, with: .color(tint.opacity(0.85)),
                       style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        for p in path.points {
            let c = CGPoint(x: px(Double(p.x)), y: py(Double(p.y)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)), with: .color(tint))
        }
        // Where the wearer is now, and the straight way to the goal.
        let end = CGPoint(x: px(path.targetWeeks), y: py(path.target))
        if let value = path.now {
            let c = CGPoint(x: px(0), y: py(value))
            var way = Path()
            way.move(to: c)
            way.addLine(to: end)
            ctx.stroke(way, with: .color(TelosColor.mint), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)),
                     with: .color(TelosColor.textPrimary))
        }
        var d = Path()
        d.move(to: CGPoint(x: end.x, y: end.y - 6))
        d.addLine(to: CGPoint(x: end.x + 6, y: end.y))
        d.addLine(to: CGPoint(x: end.x, y: end.y + 6))
        d.addLine(to: CGPoint(x: end.x - 6, y: end.y))
        d.closeSubpath()
        ctx.fill(d, with: .color(TelosColor.mint))
    }
}

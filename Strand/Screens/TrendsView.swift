import SwiftUI
import StrandDesign
import StrandAnalytics
import WhoopStore
import Foundation

// MARK: - Trends
//
// The longitudinal view, rebuilt on the locked Noop component system so every
// surface, height and gap is identical: one SegmentedPillControl for the range,
// a hero recovery ChartCard, a uniform grid of HRV / Resting HR / Day Strain
// ChartCards (all NoopMetrics.chartHeight tall), and the whole history as a
// recovery YearHeatStrip in a NoopCard. No hand-sized cards anywhere.

struct TrendsView: View {
    @EnvironmentObject var repo: Repository
    // NOTE: deliberately does NOT observe LiveState — Trends shows historical data only, and
    // observing it forced a full re-render of this subtree on every ~1 Hz live-HR tick.

    // The shared range control: W(7) / M(30) / 3M(90) / 6M(180) / 1Y(365) / ALL.
    enum Range: Int, CaseIterable, Identifiable, Sendable {
        case week = 7, month = 30, quarter = 90, half = 180, year = 365, all = 0
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .week:    return String(localized: "W")
            case .month:   return String(localized: "M")
            case .quarter: return String(localized: "3M")
            case .half:    return String(localized: "6M")
            case .year:    return String(localized: "1Y")
            case .all:     return String(localized: "ALL")
            }
        }
        /// Trailing-day window, or nil for "all history".
        var days: Int? { self == .all ? nil : rawValue }

        /// This range plus every LARGER range, ascending — the auto-expand search
        /// order when the selected window holds zero points.
        var widening: [Range] {
            let order: [Range] = [.week, .month, .quarter, .half, .year, .all]
            guard let i = order.firstIndex(of: self) else { return [.all] }
            return Array(order[i...])
        }
    }

    // The level snapshot the vital trio reads is observed by `TrendsVitalTrio`, NOT here: observing the
    // shared model re-ran this whole screen's body on each of its publishes (several per load).
    /// Pushes the Sleep screen from the third vital tile.
    @State private var openSleep = false
    /// The Biometrics tab's path push (iOS tab shell only); nil on macOS, where `openSleep` pushes.
    @Environment(\.tabRoutePush) private var tabRoutePush

    @State private var range: Range = .quarter

    // #436 — shareable offline trends report (PDF over a date range). The sheet owns its
    // own range picker; this just presents it with the loaded history.
    @State private var showingReport = false
    /// Current appearance, passed into the off-screen recap render so the shared PNG matches the app.
    @Environment(\.colorScheme) private var colorScheme

    /// Everything the data cards draw (`TrendsScreenData`): built OFF the main actor once per data / range
    /// change and assigned in ONE write. Nil until the first build lands; the cards show a light stand-in.
    /// Rest inside it is the sleep_performance COMPOSITE (the Today Rest score's number, #732), not raw
    /// efficiency; sleep_performance is a metricSeries, so the build reads it with the rest.
    @State private var screenData: TrendsScreenData?

    // #710 — browse previous weeks in the Week-in-review digest. 0 = the week containing today; each step
    // back is one Mon–Sun week earlier. Clamped so it never runs past the earliest day we hold (see
    // `weekAnchorDay` / `stepWeek`). The Trends RANGE control below is independent of this — it scopes the
    // long-form charts; this only moves the weekly digest at the top.
    @State private var weekOffset = 0

    // Effort display scale (#268) — routes the Effort small-multiple's numbers + unit. Display-only.
    @AppStorage(UnitPrefs.effortScaleKey) private var effortScaleRaw = EffortScale.hundred.rawValue
    // Trend chart style (line vs bar) — display-only; flips every trend card between the gradient line
    // and value-ramp bars. Read here at the screen root so a Settings change re-renders on return.
    @AppStorage(UnitPrefs.trendChartStyleKey) private var trendChartStyleRaw = TrendChartStyle.line.rawValue
    private var effortScale: EffortScale { UnitPrefs.resolveEffortScale(effortScaleRaw) }

    // yyyy-MM-dd → Date (en_US_POSIX, UTC), per task spec.
    private static let dayParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private func date(_ day: String) -> Date? { Self.dayParser.date(from: day) }

    // MARK: Window selection (relative to the LATEST day, with auto-expand)

    /// The latest recorded day across all history (anchors every window).
    private var latestDay: Date? {
        guard let d = repo.days.last?.day else { return nil }
        return date(d)
    }

    /// Days for a given range, taken RELATIVE TO TODAY (the phone's local date) — not the latest
    /// recorded day, which on a stale import anchored W/M/3M to months-old data so it looked current
    /// (issue #23). Empty short windows auto-widen (see `resolve`), so old imports surface under a
    /// wider range / All history instead of masquerading as recent. `.all` returns everything.
    /// ISO yyyy-MM-dd compares chronologically.

    // MARK: Resolved metrics (precomputed, see `TrendsScreenData`)
    //
    // The windowing (`HostedTrendData.resolve`, shared with the Today host cards), captions and every
    // card statistic are built OFF the main actor once per data / range change. The body used to redo
    // them on EVERY render: five window filters with a DateFormatter parse per day, the week digest
    // and the year strip, re-run by each Repository publish while the tab opened.

    /// A TrendChip for a window's period change, coloured green/rose by whether the move is good for
    /// THIS metric (`higherIsBetter`); neutral when direction has no valence or the change is flat.
    @ViewBuilder
    private func changeChip(_ change: Double?, higherIsBetter: Bool?, fmt: @escaping (Double) -> String) -> some View {
        if let d = change, abs(d) > 0.0001 {
            let sign = d >= 0 ? "+" : "−"
            let deltaText = "\(sign)\(fmt(abs(d)))"
            let color: Color = {
                guard let better = higherIsBetter else { return StrandPalette.textTertiary }
                return (d > 0) == better ? StrandPalette.statusPositive : StrandPalette.metricRose
            }()
            VStack(alignment: .leading, spacing: NoopMetrics.spaceHalf) {
                // Match the neighbouring ChartFooter columns so the delta is self-describing instead
                // of appearing as an unlabeled pill at the edge of the statistics row.
                Text("Trend")
                    .textCase(.uppercase)
                    .font(StrandFont.footnote)
                    .foregroundStyle(StrandPalette.textTertiary)
                TrendChip(text: deltaText, color: color)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(String(localized: "Trend")): \(deltaText)"))
        }
    }

    /// "Trailing 90 days" / "All history" — used as a card subtitle.
    private var rangeSubtitle: String {
        guard let n = range.days else { return String(localized: "All history") }
        return String(localized: "Trailing \(n) days")
    }

    /// The compact selector caption is intentionally split into two intrinsic-width lines.
    /// Its leading edges line up while the surrounding spacer pins the widest line to the
    /// screen's shared trailing content edge.
    @ViewBuilder
    private var rangeCaption: some View {
        if let days = range.days {
            VStack(alignment: .leading, spacing: .zero) {
                Text("Trailing")
                    .strandOverline()
                    .lineLimit(1)
                Text("\(days) days")
                    .strandOverline()
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(rangeSubtitle)
        } else {
            Text(rangeSubtitle)
                .strandOverline()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    var body: some View {
        // The liquid metric cards now tap through to their MetricDetailView (matching Today's card
        // taps + Explore's rows). On iOS each tab already supplies a NavigationStack, so those pushes
        // land in the ambient stack. On macOS the .trends detail pane has NO enclosing NavigationStack
        // (RootView), so — exactly like MetricExplorerView (#753) — wrap the scaffold in one here so the
        // pushes get Back chrome instead of hanging. The SAME shared scaffold renders on both.
        #if os(macOS)
        // Register the value routes at THIS stack's root; on iOS the tab shell's stack registers
        // them instead (once per stack — a double registration double-pushes, #38).
        NavigationStack { scaffold.tabRouteDestinations() }
        #else
        scaffold
        #endif
    }

    private var scaffold: some View {
        // DESIGN_V2 §6.4: the screen is titled like its tab.
        ScreenScaffold(title: "Health", subtitle: "The thread of you over time.",
                       // PERF (scroll): lazy column — byte-identical layout (LazyVStack == eager VStack
                       // alignment/spacing/header). The content is one inner eager VStack, so the staggered
                       // section reveal is unchanged; this only defers building that stack until it scrolls in.
                       onRefresh: { await repo.refreshEverything() },
                       lazy: true,
                       topBackground: liquidScaffoldSky()) {
            if repo.days.isEmpty {
                ComingSoon(what: repo.loaded
                    ? "Trends need history to draw. Import your WHOOP export in Data Sources to see weeks, months and years instantly."
                    : "Loading your history…")
            } else {
                    // No history work here: the data cards read `screenData`, built off the main actor.
                    // EVERY CARD IS ITS OWN ROW OF THE LAZY COLUMN (owner, 2026-12: scrolling stuttered here). A
                    // `Group` is transparent to the `LazyVStack` around it; the `VStack` this sat in was not, so
                    // the "lazy" column held ONE row and built and laid out every chart at once. The cards near
                    // the top still ripple in; the ones below the fold just appear, so nothing animates mid-scroll.
                    Group {
                        // THIS WEEK, above the muscle model (DESIGN_V2 §6.14 / HEALTH_V2 S3): the week's
                        // movement plan — aerobic minutes vs range, strength sessions, steps, the day's
                        // guidance — and on review day the Monday review. Static; re-renders only when
                        // `WeekPlanSource` publishes.
                        WeekPlanCardView(source: WeekPlanSource.shared)
                            .staggeredAppear(index: 0)
                        // MUSCLE LOAD FIRST. It is the card this tab is opened for on a lifting week,
                        // and it was sitting below four charts and a training-load panel — far enough
                        // down that the wearer had to go looking for the thing they came to see.
                        MuscleModelCardView()
                            .staggeredAppear(index: 0)
                        // PROGRESSION, directly under the muscle model and above the vitals. The two are
                        // one thought read top to bottom — where the work went, then whether it is making
                        // the wearer stronger — and separating them with four charts would make the second
                        // half of that thought something you have to go looking for, which is the mistake
                        // the muscle card itself was moved up here to fix. Self-hides nothing: it carries
                        // its own honest empty state for a log with no stored sets.
                        StrengthProgressionCardView()
                            .staggeredAppear(index: 1)
                        // Heart, lungs and sleep, directly under the muscle model. No heading of their
                        // own: the figure above already says what this part of the screen is, and a
                        // title here would label a label. The third tile IS the Sleep door.
                        TrendsVitalTrio(onOpenSleep: {
                            // On the tab's path when there is one, so re-tapping Biometrics returns.
                            if let tabRoutePush { tabRoutePush(.sleep) } else { openSleep = true }
                        })
                            .staggeredAppear(index: 2)
                        // The Biometrics strip: the latest vitals as compact glass tiles (decision 11),
                        // each with its 14-day micro-line. A value from an earlier day says so.
                        BiometricsVitalsStrip(days: repo.days)
                            .staggeredAppear(index: 2)
                        if let data = screenData {
                            // Week-in-review digest (#208) with prev/next week browsing (#710) — self-hides
                            // only when NO week in history has data. Past weeks render in the same format.
                            weeklyDigestNav(data)
                                .staggeredAppear(index: 3)
                            // The Charge / Effort / Rest trio, presented in NOOP's pip language.
                            weekInReview(data)
                                .staggeredAppear(index: 4)
                            rangeBar(recovery: data.recovery)
                            heroRecovery(recovery: data.recovery)
                            smallMultiples(data)
                        } else {
                            // First build still running: one light stand-in, no work.
                            trendsLoadingCard
                        }
                        // Long-horizon training load (CTL/ATL/TSB). Uses the FULL history, not the
                        // range window — chronic load is inherently a 42-day horizon. Self-hides its
                        // chart behind an honest "needs N more days" state until enough history exists.
                        TrainingLoadCard(days: repo.days)
                        if let data = screenData {
                            yearStrip(data)
                        }
                        exportReportRow
                        // GO DEEPER (§6.4): the deeper screens as one grouped list. They stay in More too.
                        HealthGoDeeperList()
                    }
            }
        }
        // #436 — present the offline trends-report exporter (range picker + PDF export).
        .sheet(isPresented: $showingReport) {
            TrendsReportSheet(days: repo.days)
        }
        // The data cards' build: #732's sleep_performance read (Rest = the Today Rest composite), then every
        // window, statistic, digest and the year strip OFF the main actor, landed in ONE state write.
        // Keyed on the data, the range, the Effort scale and the day; `reloadTask`, so a mere switch back
        // to the tab does not rebuild it.
        .reloadTask(id: screenDataKey) { await loadScreenData() }
        // The level snapshot the vital trio reads. Its own task: the formula walks the whole history,
        // so it must not re-run with the per-metric windows above. Not observed here (`TrendsVitalTrio`).
        .task(id: repo.refreshSeq) { await LevelBarModel.shared.refresh(repo: repo, tick: repo.refreshSeq) }
        // `isPresented` rather than `navigationDestination(item:)`, which needs macOS 14 and this
        // target is 13.
        .navigationDestination(isPresented: $openSleep) { SleepView() }
    }

    // MARK: Precomputed data load

    /// What `screenData` was built from. Cheap: two counters, the range, a preference and today's key.
    private var screenDataKey: TrendsScreenData.Key {
        TrendsScreenData.Key(seq: repo.refreshSeq, dayCount: repo.days.count, range: range,
                             effortScaleRaw: effortScaleRaw, today: Repository.localDayKey(Date()))
    }

    /// One sleep_performance read, the whole build off the main actor, ONE state write.
    @MainActor
    private func loadScreenData() async {
        let key = screenDataKey
        if let current = screenData, current.key == key { return }
        let perf = await repo.exploreSeries(key: "sleep_performance", source: "my-whoop")
        if Task.isCancelled { return }
        let box = TrendsDaysBox(days: repo.days)
        let offset = weekOffset
        let built = await runUnescalated(priority: .userInitiated) {
            TrendsScreenData.build(days: box.days, sleepPerf: perf, key: key, weekOffset: offset)
        }
        if Task.isCancelled { return }
        var next = built
        // The week stepper moved while this was building.
        if next.digestOffset != weekOffset { next.selectWeek(weekOffset) }
        screenData = next
    }

    /// Stands in for the data cards until the first build lands: no work, one fixed-height card.
    private var trendsLoadingCard: some View {
        NoopCard {
            ProgressView()
                .frame(maxWidth: .infinity)
                .frame(height: NoopMetrics.chartHeight)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Loading your history…"))
    }

    // MARK: Week-in-review digest with prev/next week browsing (#710)

    /// The anchor day (any day in the target week) for the current `weekOffset`: today shifted back by
    /// `weekOffset` whole weeks. The engine snaps it to that week's Monday.
    private var weekAnchorDay: String {
        WeeklyDigestEngine.addDays(Repository.localDayKey(Date()), weekOffset * 7)
    }

    /// Move the digest one week earlier (-1) or later (+1), clamped to [minWeekOffset, 0] — never into a
    /// future week, never past the earliest week we hold (`TrendsScreenData.minWeekOffset`).
    private func stepWeek(_ delta: Int) {
        let next = weekOffset + delta
        weekOffset = max(screenData?.minWeekOffset ?? 0, min(0, next))
        // Re-cut the digest from the prebuilt maps: one engine pass, no history walk.
        if screenData?.digestOffset != weekOffset { screenData?.selectWeek(weekOffset) }
    }

    /// The week-in-review digest for the selected week, with prev/next chevrons in its header. The digest
    /// for `weekAnchorDay` comes from the shared `WeeklyDigestSource` maps (the same builder the
    /// standalone WeeklyDigestCard uses) so past weeks render in the identical format. The whole block
    /// self-hides only when there's no data in ANY week (an all-empty history), matching the old card.
    @ViewBuilder
    private func weeklyDigestNav(_ data: TrendsScreenData) -> some View {
        let digest = data.digest
        // Only hide the navigation entirely when the WHOLE history is empty — an empty PAST week still
        // shows the header + chevrons so the user can step to a week that does hold data.
        if repo.days.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
                weekNavBar(digest: digest, minWeekOffset: data.minWeekOffset)
                if digest.isEmpty {
                    // This particular week had no readings — keep the chevrons above so the user can move on.
                    DataPendingNote(
                        title: "No readings this week",
                        message: "Step to another week with the arrows above to see its review.")
                } else {
                    WeeklyDigestContent(digest: digest, compact: true, showsHeader: false)
                        .padding(.top, NoopMetrics.space1)
                    // Share this week's recap as an image. Renders the digest card (with its header) to a
                    // PNG off-screen and hands it to the share sheet / Save panel — reuses TrendsReport's
                    // ImageRenderer path. Only offered when the week actually holds data.
                    NoopButton("Share recap", systemImage: "square.and.arrow.up", kind: .secondary) {
                        let page = WeeklyDigestContent(digest: digest, compact: true, showsHeader: true)
                            .frame(width: 380)
                            .padding(24)
                            .background(StrandPalette.surfaceBase)
                            .environment(\.colorScheme, colorScheme)
                        TrendsReportRenderer.exportPNG(page: page, suggestedName: "noop-recap-\(weekAnchorDay).png")
                    }
                }
            }
        }
    }

    /// Prev/next week stepper. Back is clamped at the earliest week we hold; forward is clamped at this
    /// week (no future weeks). Mirrors the FullDayChartView day stepper's flat accent chevrons (#597).
    private func weekNavBar(digest: WeeklyDigest, minWeekOffset: Int) -> some View {
        let atOldest = weekOffset <= minWeekOffset
        let atNewest = weekOffset >= 0
        let daysSummary = String(localized: "\(digest.daysWithData)/7 days")
        let daysAccessibility = String(localized: "\(digest.daysWithData) of 7 days had data")
        return HStack(spacing: NoopMetrics.cardInnerSpacing) {
            Button { stepWeek(-1) } label: {
                Image(systemName: "chevron.left").font(StrandFont.headline.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(atOldest ? StrandPalette.textTertiary : StrandPalette.accent)
            .disabled(atOldest)
            .accessibilityLabel("Previous week")

            Spacer()
            VStack(spacing: 2) {
                Text(weekOffset == 0 ? String(localized: "This week") : weekOffsetLabel)
                    .font(StrandFont.headline)
                    .foregroundStyle(StrandPalette.textPrimary)
                Text("\(weeklyDigestRangeLabel(digest)) · \(daysSummary)")
                    .font(StrandFont.footnote)
                    .foregroundStyle(StrandPalette.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .accessibilityLabel("\(weeklyDigestRangeLabel(digest)), \(daysAccessibility)")
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            Spacer()

            Button { stepWeek(1) } label: {
                Image(systemName: "chevron.right").font(StrandFont.headline.weight(.semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(atNewest ? StrandPalette.textTertiary : StrandPalette.accent)
            .disabled(atNewest)
            .accessibilityLabel("Next week")
        }
        .padding(.horizontal, NoopMetrics.space1)
        .accessibilityElement(children: .contain)
    }

    /// "Last week" for -1, else the count of weeks back ("3 weeks ago") for the stepper's centre label.
    private var weekOffsetLabel: String {
        let n = -weekOffset
        if n == 1 { return String(localized: "Last week") }
        return String(localized: "\(n) weeks ago")
    }

    // MARK: Week in Review — the Charge / Effort / Rest trio in pip language

    /// The three daily scores as NOOP pip rows over the resolved window: Charge (recovery, 0–100),
    /// Effort (strain, shown on the WHOOP 0–21 scale per the unit toggle) and Rest (sleep_performance
    /// composite, 0–100 — the same metric the Today Rest score shows, #732). Each value ticks up via
    /// `CountUpText`; the segmented `PipBar` cascades on appear. Self-
    /// hides when none of the three carry a window mean, so an empty history shows nothing here.
    @ViewBuilder
    private func weekInReview(_ data: TrendsScreenData) -> some View {
        let chargeAvg = data.recovery.mean
        let effortAvg = data.strain.mean   // stored 0–100 internal Effort scale
        let restAvg = data.rest.mean
        if chargeAvg != nil || effortAvg != nil || restAvg != nil {
            NoopCard {
                VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
                    SectionHeader("Week in review", overline: "Charge · Effort · Rest")
                    if let v = chargeAvg {
                        pipScoreRow(label: "Charge", value: v, range: 0...100,
                                    tint: StrandPalette.chargeColor, frac: v / 100,
                                    format: { "\(Int($0.rounded()))" })
                    }
                    if let v = effortAvg {
                        // Effort is stored 0–100 but reads on the WHOOP 0–21 scale per the unit toggle:
                        // convert the displayed number + bar position to the user's chosen Effort scale so
                        // the pip fill and the count-up value agree (both on the same scale).
                        let display = UnitFormatter.effortValue(v, scale: effortScale)
                        let maxV = UnitFormatter.effortValue(100, scale: effortScale)
                        // On the 0–21 WHOOP scale Effort reads to one decimal (e.g. "9.0"); on the 0–100
                        // scale it's a whole number — match `effortScaleMax` so the count-up format agrees.
                        let oneDecimal = effortScale == .whoop
                        // The vessel fills off the stored 0–100 internal scale (v), so it agrees with the
                        // Charge/Rest vessels regardless of the displayed Effort unit.
                        pipScoreRow(label: "Effort", value: display, range: 0...maxV,
                                    tint: StrandPalette.effortColor, frac: v / 100,
                                    format: { oneDecimal ? String(format: "%.1f", $0) : "\(Int($0.rounded()))" })
                    }
                    if let v = restAvg {
                        pipScoreRow(label: "Rest", value: v, range: 0...100,
                                    tint: StrandPalette.restColor, frac: v / 100,
                                    format: { "\(Int($0.rounded()))" })
                    }
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    /// One pip row matching `PipBarRow`'s layout, but with the value driven by `CountUpText` so the big
    /// number ticks up. UPPERCASE label + a small liquid vessel (the score as a fill) beside the big white
    /// count-up value, over the segmented count-up bar. `frac` (0…1) is the score on the shared 0–100
    /// internal scale so the three vessels read against the same fill — a small liquid accent on a single
    /// headline metric, exactly where it reads well (not on a chart).
    private func pipScoreRow(label: LocalizedStringKey, value: Double, range: ClosedRange<Double>,
                             tint: Color, frac: Double, format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: NoopMetrics.space2) {
            Text(label)
                .font(StrandFont.overline)
                .tracking(StrandFont.overlineTracking)
                .textCase(.uppercase)
                .foregroundStyle(StrandPalette.textSecondary)
            HStack(spacing: NoopMetrics.space3) {
                // Static (posed) vessel — a small liquid gauge, not a live 60fps canvas, so the three
                // in this card cost a single cached frame each (same call as Today's small vessels).
                LiquidVessel(value: max(0, min(1, frac)), tint: tint, animated: false)
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                CountUpText(value: value, format: format,
                            font: StrandFont.number(30, weight: .bold),
                            color: StrandPalette.textPrimary)
            }
            PipBar(value: value, range: range, tint: tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(format(value)))
    }

    // MARK: Export trends report (#436)

    /// A footer entry that opens the shareable-report sheet. Flat WHOOP card with a blue accent
    /// action — the icon, label and "Export" CTA all read in the accent (blue) world, no gold.
    private var exportReportRow: some View {
        NoopCard(tint: StrandPalette.accent) {
            HStack(spacing: NoopMetrics.space3) {
                Image(systemName: "doc.richtext")
                    .font(StrandFont.title2)
                    .foregroundStyle(StrandPalette.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: NoopMetrics.space1) {
                    Text("Export trends report").strandOverline()
                    Text("A shareable one-page PDF of recovery, sleep, HRV, resting HR and strain over a range, saved on your \(Platform.deviceNoun).")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: NoopMetrics.space2)
                // The card's call-to-action — routed through the unified button system (secondary kind:
                // a quiet raised capsule that reads as the card action, not the one primary on the page).
                NoopButton("Export", systemImage: "square.and.arrow.up", kind: .secondary) {
                    showingReport = true
                }
                .fixedSize()
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: Range control

    private func rangeBar(recovery: TrendsMetricData) -> some View {
        let cap = recovery.caption
        let isWide = recovery.widened
        return VStack(alignment: .leading, spacing: NoopMetrics.space2) {
            HStack(spacing: NoopMetrics.space2) {
                // Six ranges plus the trailing-window caption need to share a compact iPhone row.
                // Let the segmented control collapse to equal-width cells instead of squeezing the
                // caption narrower than one word (which wrapped the final G in TRAILING by itself).
                SegmentedPillControl(Range.allCases, selection: $range,
                                     adaptsToAvailableWidth: true) { $0.label }
                // Keep the caption's two lines internally leading-aligned, but anchor the whole
                // caption column to the page's trailing edge.
                Spacer(minLength: NoopMetrics.space2)
                rangeCaption
            }
            Text(cap)
                .font(StrandFont.footnote)
                .foregroundStyle(isWide ? StrandPalette.statusWarning : StrandPalette.textTertiary)
                .accessibilityLabel(cap)
        }
    }

    // MARK: Hero — recovery over time

    @ViewBuilder
    private func heroRecovery(recovery: TrendsMetricData) -> some View {
        let pts = recovery.points
        let avg = recovery.mean
        // Charge world — the WHOOP recovery value scale (red→yellow→green) drawn as a crisp flat line
        // with a bright "now" cap. No glow.
        let card = ChartCard(
            title: "Charge",
            // The range bar above already prints the authoritative reading-count caption;
            // the hero only names its window so the count isn't doubled in one card height.
            // The window the points are FROM: a sparse range widens, and the card must not keep the narrower name.
            subtitle: recovery.effective.days.map { String(localized: "Trailing \($0) days") } ?? String(localized: "All history"),
            trailing: avg.map { "\(Int($0.rounded()))" },
            height: NoopMetrics.chartHeight,
            chart: {
                if pts.count >= 2 {
                    glowChart(points: pts,
                              gradient: StrandPalette.recoveryGradient,
                              // Lift the ceiling ~6% so a near-100 peak and the now-cap halo
                              // clear the top gridline, matching the padded small multiples.
                              valueRange: 0...106,
                              tip: StrandPalette.chargeBright,
                              valueFormat: { "\(Int($0.rounded()))" },
                              accessibilityLabel: String(localized: "Charge trend"))
                } else {
                    sparsePlaceholder
                }
            },
            footer: {
                VStack(alignment: .leading, spacing: NoopMetrics.space2) {
                    HStack {
                        ChartFooter([
                            ("Avg", avg.map { "\(Int($0.rounded()))" } ?? "—"),
                            ("Peak", recovery.high.map { "\(Int($0.rounded()))" } ?? "—"),
                            ("Low", recovery.low.map { "\(Int($0.rounded()))" } ?? "—"),
                            ("Days", "\(pts.count)"),
                        ])
                        changeChip(recovery.change, higherIsBetter: true, fmt: { "\(Int($0.rounded()))" })
                    }
                }
            }
        )
        // Tap the hero to open the full Charge (recovery) metric detail — matching Today's card taps.
        // LiquidPressStyle gives the physical settle-inward on press (the liquid tap language). The card's
        // own rich labels (title + chart series + footer stats) are surfaced by the link's button element,
        // with a hint that a tap opens the detail.
        NavigationLink(value: TabRoute.metric("recovery")) { card }
            .buttonStyle(LiquidPressStyle())
            .accessibilityHint(Text(String(localized: "Opens the full Charge metric.")))
    }

    // MARK: Small multiples — HRV / Resting HR / Day Strain

    private func smallMultiples(_ data: TrendsScreenData) -> some View {
        let cols = [GridItem(.adaptive(minimum: 320), spacing: NoopMetrics.gap)]
        let hrv = data.hrv
        let rhr = data.rhr
        let strain = data.strain

        return VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            // No trailing window label — the range bar's overline already states it.
            SectionHeader("Daily signals", overline: "Trends")
            LazyVGrid(columns: cols, alignment: .leading, spacing: NoopMetrics.gap) {
                // HRV / Resting HR are Charge sub-signals → the Charge (green) card world, each line
                // keeping its established metric hue for legibility. Effort is the WHOOP blue strain world.
                metricChart(
                    title: "Heart rate variability", unit: "ms",
                    accessibilityTitle: String(localized: "Heart rate variability"),
                    metricKey: "hrv",
                    metric: hrv,
                    subtitle: hrv.widened ? hrv.caption : nil,
                    gradient: gradient(StrandPalette.metricPurple),
                    tip: StrandPalette.metricPurple,
                    tint: nil,
                    higherIsBetter: true,
                    range: data.hrvRange,
                    fmt: { "\(Int($0.rounded()))" }
                )
                metricChart(
                    title: "Resting heart rate", unit: "bpm",
                    accessibilityTitle: String(localized: "Resting heart rate"),
                    metricKey: "rhr",
                    metric: rhr,
                    subtitle: rhr.widened ? rhr.caption : nil,
                    gradient: gradient(StrandPalette.metricRose),
                    tip: StrandPalette.metricRose,
                    tint: nil,
                    higherIsBetter: false,
                    range: data.rhrRange,
                    fmt: { "\(Int($0.rounded()))" }
                )
                metricChart(
                    // Plotted points + range stay on the stored 0–100 scale (line shape unchanged); only the
                    // displayed numbers + unit follow the Effort-scale toggle, converted inside `fmt`. (#268)
                    title: "Effort", unit: "/ \(UnitFormatter.effortScaleMax(effortScale))",
                    accessibilityTitle: String(localized: "Effort"),
                    metricKey: "strain",
                    metric: strain,
                    subtitle: strain.widened ? strain.caption : nil,
                    // WHOOP: Effort/Strain is always BLUE — a deep→bright blue line, not the amber ramp.
                    gradient: gradient(StrandPalette.effortColor),
                    tip: StrandPalette.effortColor,
                    tint: StrandPalette.effortColor,
                    higherIsBetter: nil,
                    range: data.strainRange,
                    fmt: { UnitFormatter.effortDisplay($0, scale: effortScale) }
                )
            }
        }
    }

    @ViewBuilder
    private func metricChart(
        title: LocalizedStringKey, unit: String,
        // Plain-string series name for VoiceOver (the `title` is a LocalizedStringKey and can't be
        // re-read as a String); supplied by callers so the line announces e.g. "HRV trend".
        accessibilityTitle: String,
        // MetricCatalog key this small-multiple taps through to (its full MetricDetailView).
        metricKey: String,
        metric: TrendsMetricData,
        subtitle: String? = nil,
        gradient: Gradient,
        tip: Color,
        tint: Color?,
        higherIsBetter: Bool?,
        range: ClosedRange<Double>,
        fmt: @escaping (Double) -> String
    ) -> some View {
        let pts = metric.points
        let avg = metric.mean
        let card = ChartCard(
            title: title,
            subtitle: subtitle,
            trailing: avg.map(fmt),
            height: NoopMetrics.chartHeight,
            tint: tint,
            chart: {
                if pts.count >= 2 {
                    glowChart(points: pts, gradient: gradient, valueRange: range,
                              tip: tip, valueFormat: { "\(fmt($0)) \(unit)" },
                              accessibilityLabel: String(localized: "\(accessibilityTitle) trend"))
                } else {
                    sparsePlaceholder
                }
            },
            footer: {
                HStack {
                    ChartFooter([
                        // Plain "MEAN" to match the bare MIN/MAX columns; the unit moves into
                        // the value (e.g. "58 ms") so uppercasing can't render a shouty "MEAN MS".
                        ("Mean", avg.map { "\(fmt($0)) \(unit)" } ?? "—"),
                        ("Min", metric.low.map(fmt) ?? "—"),
                        ("Max", metric.high.map(fmt) ?? "—"),
                    ])
                    changeChip(metric.change, higherIsBetter: higherIsBetter, fmt: fmt)
                }
            }
        )
        // Each small-multiple taps through to its own metric detail (like Today's cards / Explore's rows),
        // with the liquid press settle. The chart itself is left uncluttered — no vessel over it (task).
        NavigationLink(value: TabRoute.metric(metricKey)) { card }
            .buttonStyle(LiquidPressStyle())
            .accessibilityHint(Text(String(localized: "Opens the full \(accessibilityTitle) metric.")))
    }

    // MARK: Year heat-strip

    private func yearStrip(_ data: TrendsScreenData) -> some View {
        // Always show at least a full year for context; expand to all history on ALL. Built once in
        // `TrendsScreenData` (stable cell ids: `RecoveryDay` mints a UUID per init, so rebuilding the days
        // per render re-identified every cell of the strip).
        let recoveryDays = data.yearDays
        let title = data.yearTitle
        let allDays = repo.days
        let span = data.yearSpan
        return NoopCard {
            VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
                SectionHeader("\(title)", overline: "Calendar", trailing: String(localized: "\(data.yearScored) days"))
                if recoveryDays.isEmpty {
                    sparsePlaceholder.frame(height: 120)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        YearHeatStrip(days: recoveryDays).padding(.vertical, NoopMetrics.space1 / 2)
                            // Tap: the same days as a scrubbable Charge line.
                            .chartDetail(title: "Charge", tint: StrandPalette.chargeBright,
                                         // Built only when the sheet opens.
                                         series: TrendsScreenData.recoverySeries(allDays.suffix(span)))
                    }
                    Divider().overlay(StrandPalette.hairline)
                    legend
                }
            }
        }
    }

    private var legend: some View {
        HStack(spacing: NoopMetrics.space2) {
            Text("Depleted")
                .font(StrandFont.footnote)
                .foregroundStyle(StrandPalette.textTertiary)
                .fixedSize()
            LinearGradient(gradient: StrandPalette.recoveryGradient, startPoint: .leading, endPoint: .trailing)
                .frame(maxWidth: .infinity)
                .frame(height: NoopMetrics.indicatorTrackHeight)
                .clipShape(Capsule())
                .accessibilityHidden(true)
            Text("Peaked")
                .font(StrandFont.footnote)
                .foregroundStyle(StrandPalette.textTertiary)
                .fixedSize()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Charge scale, depleted to peaked")
    }

    // MARK: Shared bits

    /// Single-color gradient (for metric lines that aren't a value ramp).
    private func gradient(_ color: Color) -> Gradient {
        Gradient(stops: [
            .init(color: color.opacity(0.55), location: 0.0),
            .init(color: color, location: 1.0),
        ])
    }

    /// A domain-tinted `TrendChart` with a crisp flat line and a bright end-cap dot at the latest
    /// point. WHOOP-flat: no underglow blur layer — the single crisp line carries the data and the
    /// fill contrast does the rest. The "now" end-cap is a small dot pinned to the final sample.
    /// Pure presentation: it forwards every value to the locked `TrendChart` unchanged.
    @ViewBuilder
    private func glowChart(points pts: [TrendPoint], gradient: Gradient, valueRange: ClosedRange<Double>,
                           tip: Color, valueFormat: @escaping (Double) -> String,
                           accessibilityLabel: String) -> some View {
        // One crisp, interactive line + area — flat, no blurred glow copy underneath (WHOOP language).
        // The "now" end-cap is drawn INSIDE this chart (nowCapColor) so it's mapped by the chart's own
        // scales and lands on the line — the previous sibling overlay guessed the plot insets and
        // floated the dot left/below the curve (#458).
        TrendChart(points: pts, gradient: gradient, valueRange: valueRange,
                   showsArea: true,
                   showsBars: TrendChartStyle(rawValue: trendChartStyleRaw) == .bar,
                   height: NoopMetrics.chartHeight,
                   // Hold-and-drag scrub (rule + weekday'd date + value). The hold gate is what leaves a
                   // plain tap to the card's NavigationLink and a swipe to the page scroll.
                   touchScrub: true,
                   valueFormat: valueFormat,
                   // Points are UTC-midnight day keys (`dayParser`), so label them in UTC.
                   dateFormat: { TrendChart.dayKeyDateString($0) },
                   accessibilityLabel: accessibilityLabel, nowCapColor: tip,
                   // Card-size: at most `plotLimit` marks; scrub and stats still read every point.
                   maxPlottedPoints: TrendsScreenData.plotLimit)
    }

    private var sparsePlaceholder: some View {
        Text("Not enough data for this window.")
            .font(StrandFont.subhead)
            .foregroundStyle(StrandPalette.textTertiary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .background(NoopPanelSurface(cornerRadius: 12))
    }
}

// MARK: - Vital trio host

/// The vital trio, observing the shared level model ITSELF, so the model's publishes (several per load)
/// redraw this one card and not the whole Biometrics tab.
private struct TrendsVitalTrio: View {
    @ObservedObject private var levelBar = LevelBarModel.shared
    let onOpenSleep: () -> Void

    init(onOpenSleep: @escaping () -> Void) {
        self.onOpenSleep = onOpenSleep
    }

    var body: some View {
        VitalTrioCardView(trend: levelBar.trend, onOpenSleep: onOpenSleep)
    }
}

// MARK: - Precomputed screen data

/// `DailyMetric` is not declared Sendable; the array is read-only once boxed.
private struct TrendsDaysBox: @unchecked Sendable {
    let days: [DailyMetric]
}

/// One Trends card metric: its resolved window and the statistics its card prints, computed once.
struct TrendsMetricData: Sendable {
    /// Every point of the window (the chart thins only what it draws).
    let points: [TrendPoint]
    let effective: TrendsView.Range
    let widened: Bool
    let caption: String
    let mean: Double?
    let low: Double?
    let high: Double?
    /// Mean of the recent half minus mean of the earlier half; nil under four points.
    let change: Double?
}

/// Everything the Trends data cards draw, built OFF the main actor once per data / range change and
/// handed to the view in one write. Pure and nonisolated: no store, no SwiftUI state.
struct TrendsScreenData: Sendable {
    /// What a build was made from; a new key rebuilds.
    struct Key: Equatable, Sendable {
        let seq: Int
        let dayCount: Int
        let range: TrendsView.Range
        let effortScaleRaw: String
        let today: String
    }

    /// The most marks an inline trend card draws; a longer window is min/max-thinned for drawing only.
    static let plotLimit = 180

    let key: Key
    let recovery: TrendsMetricData
    let hrv: TrendsMetricData
    let rhr: TrendsMetricData
    let strain: TrendsMetricData
    /// Rest = the sleep_performance composite (#732).
    let rest: TrendsMetricData
    let hrvRange: ClosedRange<Double>
    let rhrRange: ClosedRange<Double>
    let strainRange: ClosedRange<Double>

    /// Week digest (#710): the per-metric maps once, re-cut per week.
    let digestMaps: [WeeklyMetric: [String: Double]]
    let effortDisplayFactor: Double
    /// The most negative week offset with data behind it.
    let minWeekOffset: Int
    private(set) var digestOffset: Int
    private(set) var digest: WeeklyDigest

    /// Year heat-strip.
    let yearDays: [RecoveryDay]
    let yearSpan: Int
    let yearTitle: String
    let yearScored: Int

    /// Re-cut the digest for another week from the prebuilt maps.
    mutating func selectWeek(_ offset: Int) {
        digest = Self.weekDigest(digestMaps, today: key.today, offset: offset, factor: effortDisplayFactor)
        digestOffset = offset
    }

    /// The year strip's Charge as a detail series. Built only when the sheet opens.
    static func recoverySeries(_ days: ArraySlice<DailyMetric>) -> [ChartSeriesPoint] {
        days.compactMap { d in d.recovery.flatMap { ChartSeriesPoint(dayKey: d.day, value: $0) } }
    }

    // yyyy-MM-dd → Date (en_US_POSIX, UTC), as the screen has always parsed day keys.
    private static let dayParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func build(days: [DailyMetric], sleepPerf: [(day: String, value: Double)],
                      key: Key, weekOffset: Int) -> TrendsScreenData {
        let perf = Dictionary(sleepPerf.map { ($0.day, $0.value) }, uniquingKeysWith: { _, last in last })
        let range = key.range
        let recovery = metric(days, range) { $0.recovery }
        let hrv = metric(days, range) { $0.avgHrv }
        let rhr = metric(days, range) { $0.restingHr.map(Double.init) }
        let strain = metric(days, range) { $0.strain }
        let rest = metric(days, range) { perf[$0.day] }

        let maps = WeeklyDigestSource.byMetric(from: days)
        let factor = UnitPrefs.currentEffortDisplayFactor()

        let stripDays = max(range.days ?? days.count, 365)
        let yearDays: [RecoveryDay] = days.suffix(stripDays).compactMap { d in
            guard let dt = dayParser.date(from: d.day) else { return nil }
            return RecoveryDay(date: dt, score: d.recovery)
        }
        let title = (range == .all && days.count > 365)
            ? String(localized: "Charge (all history)") : String(localized: "Charge (past year)")

        return TrendsScreenData(
            key: key, recovery: recovery, hrv: hrv, rhr: rhr, strain: strain, rest: rest,
            hrvRange: HostedTrendData.valueRange(hrv.points, fallback: 20...120),
            rhrRange: HostedTrendData.valueRange(rhr.points, fallback: 40...80),
            strainRange: HostedTrendData.valueRange(strain.points, fallback: 0...100),
            digestMaps: maps, effortDisplayFactor: factor,
            minWeekOffset: weekOffsetFloor(earliest: days.first?.day, today: key.today),
            digestOffset: weekOffset,
            digest: weekDigest(maps, today: key.today, offset: weekOffset, factor: factor),
            yearDays: yearDays, yearSpan: stripDays, yearTitle: title,
            yearScored: yearDays.filter { $0.score != nil }.count)
    }

    /// The window via the shared `HostedTrendData.resolve` (the Today host cards resolve the same way),
    /// plus the card's statistics over every point of it.
    private static func metric(_ days: [DailyMetric], _ selected: TrendsView.Range,
                               _ value: (DailyMetric) -> Double?) -> TrendsMetricData {
        let r = HostedTrendData.resolve(days: days, selected: selected, value: value)
        let vals = r.points.map(\.value)
        let mean: Double? = vals.isEmpty ? nil : vals.reduce(0, +) / Double(vals.count)
        return TrendsMetricData(points: r.points, effective: r.effective,
                                widened: r.effective != selected,
                                caption: caption(count: r.points.count, eff: r.effective, selected: selected),
                                mean: mean, low: vals.min(), high: vals.max(),
                                change: periodChange(vals))
    }

    /// The window's trend as mean-of-recent-half minus mean-of-earlier-half; nil too short to split.
    private static func periodChange(_ vals: [Double]) -> Double? {
        guard vals.count >= 4 else { return nil }
        let mid = vals.count / 2
        let earlier = vals.prefix(mid)
        let recent = vals.suffix(vals.count - mid)
        guard !earlier.isEmpty, !recent.isEmpty else { return nil }
        let e = earlier.reduce(0, +) / Double(earlier.count)
        let r = recent.reduce(0, +) / Double(recent.count)
        return r - e
    }

    /// "N readings · 3 months", or the widened form when the selected window was too sparse.
    private static func caption(count n: Int, eff: TrendsView.Range, selected: TrendsView.Range) -> String {
        if eff != selected {
            return n == 1
                ? String(localized: "1 reading · sparse, widened to \(name(for: eff))")
                : String(localized: "\(n) readings · sparse, widened to \(name(for: eff))")
        }
        return n == 1
            ? String(localized: "1 reading · \(name(for: selected))")
            : String(localized: "\(n) readings · \(name(for: selected))")
    }

    private static func name(for r: TrendsView.Range) -> String {
        switch r {
        case .week:    return String(localized: "week")
        case .month:   return String(localized: "month")
        case .quarter: return String(localized: "3 months")
        case .half:    return String(localized: "6 months")
        case .year:    return String(localized: "year")
        case .all:     return String(localized: "all history")
        }
    }

    /// The digest for the week `offset` weeks from today's.
    private static func weekDigest(_ maps: [WeeklyMetric: [String: Double]], today: String,
                                   offset: Int, factor: Double) -> WeeklyDigest {
        WeeklyDigestEngine.build(byMetric: maps,
                                 anchorDay: WeeklyDigestEngine.addDays(today, offset * 7),
                                 effortDisplayFactor: factor)
    }

    /// Whole weeks between the earliest day's week and this week, as a negative offset (0 when empty or
    /// unparseable). Capped at ~10 years so a bad date can't spin.
    private static func weekOffsetFloor(earliest: String?, today: String) -> Int {
        guard
            let earliest,
            let earliestMon = WeeklyDigestEngine.mondayOfWeek(containing: earliest),
            let thisMon = WeeklyDigestEngine.mondayOfWeek(containing: today)
        else { return 0 }
        var off = 0
        var mon = thisMon
        while mon > earliestMon && off > -520 {
            mon = WeeklyDigestEngine.addDays(mon, -7)
            off -= 1
        }
        return off
    }
}

// MARK: - Biometrics vitals strip

/// The latest vitals as compact tiles: resting HR, HRV, respiratory rate, SpO₂ and the skin-temperature
/// deviation. Each reads today's row; when today has none it shows the most recent of the last seven days
/// as CARRIED (secondary numeral + "Carried · d MMM"), and older than that it abstains with "—". The
/// micro-line is the last 14 days, a missing day breaking the line (NaN), never bridged.
///
/// COST: static; a pass over the last 14 rows per `repo.days` change.
struct BiometricsVitalsStrip: View {
    let days: [DailyMetric]

    private struct Reading {
        let value: Double?
        let carriedFrom: Date?
        let spark: [Double]
    }

    private func reading(_ value: (DailyMetric) -> Double?) -> Reading {
        let today = Repository.localDayKey(Date())
        let recent = Array(days.suffix(14))
        let spark = recent.map { value($0) ?? .nan }
        let floor = WeeklyDigestEngine.addDays(today, -6)
        guard let latest = days.last(where: { $0.day >= floor && $0.day <= today && value($0) != nil }),
              let v = value(latest) else {
            return Reading(value: nil, carriedFrom: nil, spark: spark)
        }
        return Reading(value: v,
                       carriedFrom: latest.day == today ? nil : Self.date(latest.day),
                       spark: spark)
    }

    var body: some View {
        let rhr = reading { $0.restingHr.map(Double.init) }
        let hrv = reading { $0.avgHrv }
        let resp = reading { $0.respRateBpm }
        let spo2 = reading { $0.spo2Pct }
        // Deviation only: imports write an ABSOLUTE wrist °C into the same column, which is not a
        // deviation and is dropped here rather than shown as "+33 °C" (HEALTH_V2 H7a).
        let skin = reading { m in m.skinTempDevC.flatMap { VitalBands.isAbsoluteSkinTemp($0) ? nil : $0 } }
        TelosTileGrid(maxColumns: 3) {
            TelosMetricTile("Resting HR", value: rhr.value, unit: "bpm",
                            absentReason: Text("No night recorded"), carriedFrom: rhr.carriedFrom,
                            sparkline: rhr.spark, ink: TelosColor.heartInk, sparkColor: TelosColor.heart,
                            icon: "heart", iconTint: TelosColor.heart)
                .chartDetail(title: "Resting HR", unit: "bpm", tint: TelosColor.heart,
                             series: Self.history(days) { $0.restingHr.map(Double.init) })
            TelosMetricTile("HRV", value: hrv.value, unit: "ms",
                            absentReason: Text("No night recorded"), carriedFrom: hrv.carriedFrom,
                            sparkline: hrv.spark, ink: TelosColor.focusInk, sparkColor: TelosColor.focus,
                            icon: "waveform.path.ecg", iconTint: TelosColor.focus)
                .chartDetail(title: "HRV", unit: "ms", tint: TelosColor.focus,
                             series: Self.history(days) { $0.avgHrv })
            TelosMetricTile("Resp",value: resp.value, unit: "br/min", format: TelosFormat.decimal(1),
                            absentReason: Text("No night recorded"), carriedFrom: resp.carriedFrom,
                            sparkline: resp.spark, ink: TelosColor.lungsInk, sparkColor: TelosColor.lungs,
                            icon: "lungs", iconTint: TelosColor.lungs)
                .chartDetail(title: "Resp", unit: "br/min", decimals: 1, tint: TelosColor.lungs,
                             series: Self.history(days) { $0.respRateBpm })
            TelosMetricTile("SpO₂",value: spo2.value, unit: "%",
                            absentReason: Text("No night recorded"), carriedFrom: spo2.carriedFrom,
                            sparkline: spo2.spark, ink: TelosColor.lungsInk, sparkColor: TelosColor.teal,
                            icon: "drop", iconTint: TelosColor.teal)
                .chartDetail(title: "SpO₂", unit: "%", tint: TelosColor.teal,
                             series: Self.history(days) { $0.spo2Pct })
            TelosMetricTile("Skin temp",value: skin.value, unit: "°C",
                            format: { TelosFormat.signedDelta($0, digits: 1) },
                            absentReason: Text("No night recorded"), carriedFrom: skin.carriedFrom,
                            sparkline: skin.spark, ink: TelosColor.textPrimary, sparkColor: TelosColor.amber,
                            icon: "thermometer.medium", iconTint: TelosColor.amber)
                .chartDetail(title: "Skin temp", format: { "\(TelosFormat.signedDelta($0, digits: 1)) °C" },
                             tint: TelosColor.amber,
                             series: Self.history(days) { m in
                                 m.skinTempDevC.flatMap { VitalBands.isAbsoluteSkinTemp($0) ? nil : $0 }
                             })
        }
    }

    /// One column's whole stored history, for the tap-through detail chart. Built only when it opens.
    static func history(_ days: [DailyMetric], _ value: (DailyMetric) -> Double?) -> [ChartSeriesPoint] {
        days.compactMap { d in value(d).flatMap { ChartSeriesPoint(dayKey: d.day, value: $0) } }
    }

    static func date(_ ymd: String) -> Date? {
        guard let (y, m, d) = WeeklyDigestEngine.parseYMD(ymd) else { return nil }
        return Calendar.current.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
    }
}

// MARK: - Go deeper (§6.4)

/// Health Monitor, Explore, Sleep, Stress, Compare and Look ahead as one grouped list (§5.8 rows). The
/// routes are `TabRoute` values, every one — a closure link here bypassed the tab's path, so re-tapping
/// Biometrics from Compare or Look ahead could not return to the tab's root.
struct HealthGoDeeperList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: TelosSpace.sectionHeaderGap) {
            Text("Go deeper")
                .telosScale()
                .textCase(.uppercase)
                .foregroundStyle(TelosColor.textTertiary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                NavigationLink(value: TabRoute.health) {
                    TelosListRow("Health Monitor", systemImage: "heart.text.square", iconTint: TelosColor.heart,
                                 showsChevron: true)
                }
                .buttonStyle(TelosRowButtonStyle())
                TelosListDivider()
                NavigationLink(value: TabRoute.metricExplorer) {
                    TelosListRow("Explore", systemImage: "square.grid.2x2", iconTint: TelosColor.mint,
                                 showsChevron: true)
                }
                .buttonStyle(TelosRowButtonStyle())
                TelosListDivider()
                NavigationLink(value: TabRoute.sleep) {
                    TelosListRow("Sleep", systemImage: "moon.stars", iconTint: TelosColor.rest,
                                 showsChevron: true)
                }
                .buttonStyle(TelosRowButtonStyle())
                TelosListDivider()
                NavigationLink(value: TabRoute.stress) {
                    TelosListRow("Stress", systemImage: "waveform.path", iconTint: TelosColor.stress,
                                 showsChevron: true)
                }
                .buttonStyle(TelosRowButtonStyle())
                TelosListDivider()
                NavigationLink(value: TabRoute.compare) {
                    TelosListRow("Compare", systemImage: "chart.xyaxis.line", iconTint: TelosColor.teal,
                                 showsChevron: true)
                }
                .buttonStyle(TelosRowButtonStyle())
                TelosListDivider()
                // Look ahead (decision 13): projections on the current trend vs the plan.
                NavigationLink(value: TabRoute.lookAhead) {
                    TelosListRow("Look ahead", systemImage: "chart.line.uptrend.xyaxis",
                                 iconTint: TelosColor.mint, showsChevron: true)
                }
                .buttonStyle(TelosRowButtonStyle())
            }
            .frostedCardSurface()
        }
    }
}

/// `LookAheadView` reads the `AppModel` as an environment object. This host hands it the live model
/// WITHOUT observing it (`appModelRef`), so a screen that only links there never subscribes to the model.
/// Used by the Health tab and the week review.
struct LookAheadDestination: View {
    @Environment(\.appModelRef) private var appModelRef

    var body: some View {
        if let model = resolvedAppModel(appModelRef) {
            LookAheadView().environmentObject(model)
        } else {
            ProgressView()
        }
    }
}

#if DEBUG
@MainActor
private func previewRepo() -> Repository {
    let repo = Repository(deviceId: "preview")
    let cal = Calendar(identifier: .gregorian)
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone(identifier: "UTC")
    fmt.dateFormat = "yyyy-MM-dd"
    let today = Date()
    var seeded: [DailyMetric] = []
    let span = 365 * 3
    for i in stride(from: span - 1, through: 0, by: -1) {
        guard let d = cal.date(byAdding: .day, value: -i, to: today) else { continue }
        let phase = Double(span - 1 - i)
        let rec = 55 + 28 * sin(phase / 11.0) + Double((Int(phase) * 31) % 17) - 8
        let hrv = 58 + 16 * sin(phase / 9.0) + Double((Int(phase) * 13) % 11) - 5
        let rhr = 52 + 4 * sin(phase / 7.0) + Double((Int(phase) * 7) % 5) - 2
        let strain = 9 + 6 * sin(phase / 5.0 + 1.2) + Double((Int(phase) * 5) % 4) - 2
        let gap = Int(phase) % 23 == 0
        seeded.append(DailyMetric(
            day: fmt.string(from: d),
            totalSleepMin: 420, efficiency: 0.9, deepMin: 90, remMin: 110, lightMin: 200,
            disturbances: 6, restingHr: gap ? nil : Int(rhr.rounded()),
            avgHrv: gap ? nil : max(15, hrv), recovery: gap ? nil : max(2, min(99, rec)),
            strain: gap ? nil : max(0, min(21, strain)), exerciseCount: 1
        ))
    }
    repo.days = seeded
    repo.loaded = true
    return repo
}

#Preview("Trends") {
    TrendsView()
        .environmentObject(previewRepo())
        .environmentObject(LiveState())
        .frame(width: 960, height: 960)
        .preferredColorScheme(.dark)
}
#endif

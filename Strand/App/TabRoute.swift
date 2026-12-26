import SwiftUI

// MARK: - TabRoute
//
// Value-based routes for every push that leaves a primary tab's ROOT (#198, Path A). The iOS tab
// shell binds each tab's `NavigationStack` to a `NavigationPath`, and a path only tracks pushes
// made through it — a closure-destination `NavigationLink` bypasses the path entirely. So the
// root-level links in the tab roots must push a VALUE for "re-tap the active tab" to pop back to
// the root (#135) without the #197 rebuild. Deeper links stay closure-based on purpose: popping a
// route off the path also pops everything pushed above it, so only the first hop needs a value.
//
// Shared with macOS because the tab roots (TodayView / LiquidTodayView / TrendsView) are the SAME
// views the sidebar shell hosts — every `NavigationStack` that hosts one must register
// `tabRouteDestinations()`, and must register it exactly ONCE: the same value type resolving
// against two registrations in one stack double-pushes (see MetricExplorerView, #38).

/// One first-hop destination reachable from a tab root. `Hashable` so it can ride a `NavigationPath`.
enum TabRoute: Hashable {
    /// The whole-day, full-resolution HR timeline (Liquid Today's live-HR card tap, #979).
    case fullDayChart
    /// One metric's detail page by `MetricCatalog` key — the same tap-through Today's cards and
    /// Trends' small-multiples share. Each card opens ITS metric (2026-07-02: not the shared
    /// Health screen).
    case metric(String)
    /// One metric's detail by BOTH key and source. `steps` exists under several sources (my-whoop,
    /// apple-health, xiaomi-band); routing by bare key alone resolves whichever catalog entry is
    /// declared first, so a card's tap-through would silently depend on declaration order. This pins
    /// the exact source, so the catalog's ordering can never decide where a card taps through.
    case metricSourced(key: String, source: String)
    case metricExplorer
    case workouts
    case dataSources
    case stress
    case sleep
    case health
    case hydration
    case coupled
    /// The Habits hub (Liquid Today's entry beside the quest strip). A route so the push rides the path.
    case habits
    /// Compare and Look ahead, from Biometrics' "Go deeper" list.
    case compare
    case lookAhead
    /// The Charge detail (Home's Charge ring). Carries the ring's own figure so the two never disagree.
    case charge(ChargeHeroFigure)
    /// The desk display's readings over time (Home's room part).
    case room
    /// HRV and resting heart rate, both charts at once (Home's strip cell that shows both).
    case heartVitals
}

// MARK: - Pushing a route onto the enclosing tab's path
//
// THE REASON THIS EXISTS: a tap that is not a `NavigationLink` (a ring, a tile's `onOpen`, a mission's
// `navigate`) used to push through `navigationDestination(isPresented:)`, and an `isPresented` push is
// NOT on the tab's `NavigationPath`. Re-tapping Home from the Sleep screen a ring opened therefore found
// an EMPTY path, took the "already at root" branch (scroll to top) and left the wearer on Sleep. The iOS
// tab shell injects this action on every tab stack that registers `tabRouteDestinations()`, so those taps
// append a VALUE to the path instead and the reselect pops them like any other push. Nil everywhere else
// (macOS, sheets, previews): callers then keep their `isPresented` fallback.

/// Appends a `TabRoute` to the enclosing tab's `NavigationPath`.
///
/// EQUATABLE ON THE TAB, not on the closure: the shell rebuilds this value on every one of its body
/// passes, and a non-equatable environment value would count as changed each time and re-evaluate every
/// reader (Today, Biometrics) along with the shell. The closure writes through `@State` storage, so an
/// older copy of it appends to the same, current path.
struct TabRoutePushAction: Equatable {
    let tab: Int
    let push: (TabRoute) -> Void

    func callAsFunction(_ route: TabRoute) { push(route) }

    static func == (lhs: TabRoutePushAction, rhs: TabRoutePushAction) -> Bool { lhs.tab == rhs.tab }
}

private struct TabRoutePushKey: EnvironmentKey {
    static let defaultValue: TabRoutePushAction? = nil
}

extension EnvironmentValues {
    /// The enclosing tab's path push, or nil outside the iOS tab shell's stacks.
    var tabRoutePush: TabRoutePushAction? {
        get { self[TabRoutePushKey.self] }
        set { self[TabRoutePushKey.self] = newValue }
    }
}

extension View {
    /// Maps every `TabRoute` push to its screen. Apply once to the ROOT content of each
    /// `NavigationStack` that hosts a tab-root view (the iOS tab shell's stacks; the macOS
    /// Today detail pane and TrendsView's own macOS wrap).
    func tabRouteDestinations() -> some View {
        navigationDestination(for: TabRoute.self) { route in
            tabRouteScreen(route)
        }
    }

    /// One route, as its screen.
    ///
    /// EXHAUSTIVE, AND SHARED. Liquid Today pushes some of its taps through an `isPresented` binding
    /// rather than through `navigationDestination(for:)` — the item form needs macOS 14 and this
    /// target is 13 — so it had its own switch, which handled two cases and returned `EmptyView()` for
    /// the rest. The water tile and the energy tile therefore navigated to a blank screen: the tap
    /// registered, the push happened, and nothing arrived. A shared exhaustive switch means the
    /// compiler now stops the next route from dead-ending the same way.
    @ViewBuilder
    func tabRouteScreen(_ route: TabRoute) -> some View {
        switch route {
        case .fullDayChart: FullDayChartView()
        case .metric(let key):
            // Every caller passes a catalog key, so the fallback is theoretical; Health is the
            // catch-all vitals surface. (Pre-#198 Trends fell back to the Explorer instead —
            // unified here rather than carrying two never-taken branches.)
            if let m = MetricCatalog.all.first(where: { $0.key == key }) {
                MetricDetailView(metric: m)
            } else {
                HealthView()
            }
        case .metricSourced(let key, let source):
            // Exact (key, source) resolution, order-independent. Fall back to the bare-key entry,
            // then Health, so a stale route can never dead-end.
            if let m = MetricCatalog.metric(key: key, source: source)
                ?? MetricCatalog.all.first(where: { $0.key == key }) {
                MetricDetailView(metric: m)
            } else {
                HealthView()
            }
        case .metricExplorer: MetricExplorerView()
        case .workouts: WorkoutsView()
        case .dataSources: DataSourcesView()
        case .stress: StressView()
        case .sleep: SleepView()
        case .health: HealthView()
        case .hydration: HydrationView()
        case .coupled: CoupledView()
        // Reads `AppModel` as an environment object; every host that pushes this route (the iOS tab
        // stacks) sits under the app root's injection.
        case .habits: HabitsHubView()
        case .compare: CompareView()
        case .lookAhead: LookAheadDestination()
        // Reads `Repository` as an environment object, like Stress and Sleep above.
        case .charge(let figure): ChargeDetailView(figure: figure)
        case .room: RoomHistoryView()
        case .heartVitals: HeartVitalsView()
        }
    }
}

/// The metric keys the hero rings and their Key-Metrics tiles route to, named rather than repeated as
/// literals.
///
/// Both Apple Today shells render those rings and both used their own copies of the strings, so the
/// pairing lived in three places at once including the test that was meant to guard it.
///
/// Not every ring uses one. A ring opens the RICHEST explanation its shell has, so Charge keeps its
/// breakdown sheet wherever that sheet exists (the classic Today, and Android) and takes a route only on
/// the Liquid Today, which has no breakdown to offer. Effort and Rest have no breakdown anywhere, so a
/// route is the richest thing they have and every surface uses one. `TabRoute.metric`
/// falls back to the Health screen on a key it does not recognise, which is the reason this is worth
/// pinning: a rename leaves the ring tappable, animating, and landing on the wrong screen with nothing
/// logged and nothing to notice.
///
/// Twin of Android's `HERO_CHARGE_METRIC_KEY` and friends, with ONE deliberate difference: Rest routes on
/// `sleep_performance` here and on `rest` there, because the two platforms' detail screens resolve
/// different key spaces. Making them agree would break the Android side, not fix anything here.
///
/// SCOPE, since the same three strings appear elsewhere meaning something else. These are CATALOG keys,
/// resolved through `MetricCatalog`. The Liquid Key-Metrics tiles take them too, because that parameter
/// resolves the tile's destination through the same catalog, which is the pairing the hero-ring test
/// exists to guard. What does NOT belong here is the series key space: `exploreSeries(key:)`,
/// `resolvedSeries(key:)`, `sparks[...]` and the classic hero's `provenanceKey` happen to spell two of
/// these the same way while asking a different question. Android's `rest` against `sleep_performance` is
/// the standing proof that two key spaces looking alike is not the same as being one.
enum HeroRingMetric {
    static let charge = "recovery"
    static let effort = "strain"
    static let rest = "sleep_performance"

    /// Charge, Effort, Rest, in the order the hero row renders them.
    static let all = [charge, effort, rest]
}

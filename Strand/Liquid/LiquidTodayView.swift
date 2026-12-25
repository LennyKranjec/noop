//  LiquidTodayView.swift
//  NOOP · Liquid design language — the Today screen, rebuilt in the liquid finish.
//
//  This is the FULL Today, re-created faithfully from the locked mockup
//  (scratchpad/liquid-metal-home.html): sky title + record/add/battery controls,
//  the three scores as liquid vessels with a card-level source badge, the live heart-rate
//  thread, the five "your cards" as liquid chips, a greeting + readiness pills,
//  Synthesis, Recovery Vitals, a Key Metrics grid (incl. steps), Last Workouts
//  and Data Sources. Every value binds to the SAME real data the classic
//  TodayView reads (accessors verified against TodayView.swift), and every tap
//  routes to the same public destination. The sky is a fixed, full-bleed
//  background (edge-to-edge under the status bar, does not scroll).

import SwiftUI
import Combine
import StrandDesign
import WhoopStore
import StrandAnalytics
import StrandImport

struct LiquidTodayView: View {
    @AppStorage(DayCycleMode.storageKey) private var dayCycleModeRaw = DayCycleMode.sleepOnset.rawValue
    private var dayCycleMode: DayCycleMode { DayCycleMode.persisted(dayCycleModeRaw) }
    @EnvironmentObject var repo: Repository
    @EnvironmentObject var router: NavRouter
    @EnvironmentObject var profile: ProfileStore
    /// The coach, for today's mission. Read here rather than inside the marquee so one screen owns the
    /// one-per-day generation and the strip stays a pure renderer.
    // NOT observed: the coach publishes on every streamed chunk, and this view only calls it from
    // actions/tasks (it never renders coach state), so a non-observing reference is enough.
    @Environment(\.coachEngine) private var coachRef
    private var coach: AICoachEngine { requireCoach(coachRef) }
    // For the pull-to-sync gesture (#334): a pull kicks a manual strap history offload via ble.syncNow().
    // Observe BLEManager, NOT AppModel — AppModel @Publishes `bpm` on the ~1 Hz HR tick, so observing it
    // would re-render all of Today every second (the exact churn the LiveState leaves isolate). BLEManager
    // only publishes connect/discovery state, never HR. Injected at the app roots beside .environmentObject(model).
    @EnvironmentObject var ble: BLEManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Low Power Mode — and the in-app "Reduce motion in NOOP" toggle — pose the sky still too, the
    /// behaviour the comment on the sky branch below has always described. Neither has a SwiftUI
    /// environment key, hence the shared monitor.
    @ObservedObject private var motion = NoopMotionState.shared
    private var poseStill: Bool { motion.poseStill(reduceMotion) }

    /// Shared with the real Today's card-customise editor so the two stay in sync.
    @AppStorage(DashboardCardPrefs.selectionKey) private var dashboardCardsRaw = ""
    /// #today-hosted-cards: the ordered Trends/Sleep cards the user has hosted in Today. Empty by default
    /// (opt-in); rendered by the `.addedCards` section. Shared @AppStorage key with Android.
    @AppStorage(HostedCardPrefs.selectionKey) private var hostedCardsRaw = ""
    /// #989 parity with classic Today + Android: the hydration card is opt-in twice over — the feature
    /// toggle AND an explicit add in CUSTOMISE. Liquid filtered on neither, so a user who added the card
    /// and later switched the feature off kept a permanently-blank row.
    @AppStorage(HydrationStore.enabledKey) private var hydrationEnabled = false
    /// Today's hydration total + goal (ml), resolved in `load()`. nil → the card shows "—".
    @State private var hydrationTotalML: Double?
    @State private var hydrationGoalML: Int?

    // MARK: - The WHOOP trio, the mission and the flames
    //
    // All four are read in `load()` and held here rather than derived in `body`: each is a store round
    // trip, and `body` runs on every HR tick.

    /// WHOOP's own row for the selected day, read straight from the cloud source. Nil when the account
    /// is not connected, or when WHOOP has not scored that day yet.
    @State private var cloudDay: DailyMetric?
    /// True when `cloudDay` is a CARRIED earlier day rather than the selected one. The hero's footer
    /// shows that day's date, which is what makes the carry honest rather than a silent substitution.
    @State private var cloudIsCarried = false
    /// What today's Charge is missing, read only when there is none.
    @State private var chargeGap: ChargeGap?
    @State private var showBedroomSettings = false
    // THE ROOM is drawn by the hero's own pill leaves (`HomeContextPillRow`, `HomeWindowAdvicePill`), which
    // observe `BedroomClimate` themselves — this screen no longer observes it for one flag (§2.1 rule 5).
    /// The Level timeline, opened from the hero's LEVEL block.
    @State private var showLevelTimeline = false
    /// The Habits hub, opened from its entry beside the quest strip (coordinator decision 3).
    @State private var showHabitsHub = false
    /// How settled the app's OWN Charge / Rest are for the selected day (the persisted `ScoreConfidence`
    /// tiers). Only applied when the ring shows the app's own figure; an unreadable tier is no badge.
    @State private var chargeConfidence: TelosConfidence = .solid
    @State private var restConfidence: TelosConfidence = .solid
    /// The same persisted tier for the app's own Effort (`ScoreConfidence.SeriesKey.effort`).
    @State private var effortConfidence: TelosConfidence = .solid
    /// The newest body weight on or before the selected day: the morning weigh-in or Apple Health, the
    /// weigh-in winning its day (`Repository.weightByDay`). Read in `load()`, never in `body`.
    @State private var latestWeight: WeightReading? = nil
    /// Today's line from the weekly movement plan (HEALTH_V2 S3), shown in the STATE card. Nil when the
    /// plan has not evaluated today.
    @State private var weekGuidanceLine: String?
    // THE DYNAMIC ORDER's inputs (decision 15, `TodayDynamicOrder`). Each is written only when it changes,
    // so the minute clock and the stores that feed them never re-render Today on their own.
    // NOT observed: the shell's de-duplicated-publisher pattern for the one flag this needs.
    @Environment(\.appModelRef) private var appModelRef
    @Environment(\.scenePhase) private var scenePhase
    @State private var workoutActive = false
    @State private var penaltyOpen = false
    @State private var trialAnswerPending = false
    @State private var orderMinute: Int = LiquidTodayView.minuteOfDay(Date())
    @State private var windDownStartMinute: Int?
    @State private var morningFlowDone: Bool = LiquidTodayView.morningFlowDoneNow(Date())
    /// NOOP's own Charge / Effort / Rest for the selected day, each 0–100. The hero's first choice.
    @State private var noopCharge: Double?
    @State private var noopEffort: Double?
    @State private var noopRest: Double?
    /// Before/after stress of the recovery sessions in LAST WORKOUTS, keyed by `WorkoutStressDelta.key`.
    @State private var workoutStress: [String: WorkoutStressDelta.Delta] = [:]
    /// WHOOP's own `sleep_performance_percentage`, banked on the series seam.
    ///
    /// BANKED, NOT RE-SCORED. An earlier cut ran this app's own scorer over the night instead, which
    /// produces a different number from the one the wearer reads in WHOOP's app — on a ring labelled
    /// WHOOP. Two definitions of "sleep score" on one tile is a bug, not a rounding difference.
    @State private var cloudSleepScore: Double?
    /// Today's mission, as the running line above the hero. Nil until one has been written.
    @State private var dailyMission: String?
    /// The three flames. Empty until the first read, which is also the empty state the strip draws.
    @State private var streaks: [Streak] = []
    /// A ring / tile tap's destination OUTSIDE the iOS tab shell (macOS, a sheet host). Inside the shell
    /// `openRoute` appends to the tab's path instead, so a re-tap of Home can pop it.
    @State private var heroTap: TabRoute?
    /// The sky, on the hero's footer. Seeded from the last known reading so the row is not empty for the
    /// duration of a request.
    @State private var weather: WeatherNow? = WeatherService.lastKnown
    /// What the day is measurably short of, worst first. Empty until the first read.
    @State private var deficits: [DayDeficit] = []
    /// The day's energy bank. Nil when there is no opening balance to draw one from.
    @State private var energy: EnergyBalance?
    /// A ritual that has just run and has something to show.
    @State private var ritual: RitualResult?

    // async-loaded via the confirmed Repository accessors
    @State private var restScore: Double?          // sleep_performance, day-keyed
    /// Input providers for the three scores, keyed by recovery / strain / sleep_performance.
    @State private var heroProviderByMetric: [String: ScoreInputProvider] = [:]
    @State private var stress: Double?             // StressModel(...).score, 0–3
    @State private var fitnessAge: Double?         // exploreSeries("fitness_age").last
    @State private var vo2max: Double?             // exploreSeries("vo2max_est").last (#1391)
    @State private var vitality: Double?           // exploreSeries("vitality").last
    // Queue 11a: day-keyed "spo2_candidate" metricSeries (WHOOP `spo2_candidate_82` or Oura
    // ceiling@100 `0x6F`, device-conditional — see `IntelligenceEngine`). Empty when the
    // experimental toggle is OFF (the engine writes nothing) or the owner has no in-band reading.
    // Read unconditionally like the classic TodayView's `spo2CandidateSpark` — always empty when
    // the toggle is off, so no separate gate is needed at fetch time.
    @State private var spo2CandidateByDay: [String: Double] = [:]
    @State private var stepsEst: Double?           // steps_est, day-keyed to the selected day (fallback)
    @State private var importedStepsDay: Int?      // Apple Health steps for the selected day (middle tier)
    @State private var importedActiveKcalDay: Double?  // #616: Apple Health active energy for the day (calorie fallback)
    @State private var hrValues: [Double] = []     // hrBuckets since midnight → 5-min means
    /// Line identity for [hrValues], from the bucket timestamps this used to discard (#2082).
    ///
    /// A bucket with no samples is simply absent from the aggregate, so mapping straight to `bpm` closed
    /// every hole up and drew a day of sparse live windows as one continuous line. That bites hardest on a
    /// strap whose history never offloads, where heart rate exists ONLY for the windows it was connected.
    @State private var hrSegments: [String] = []
    @State private var workouts: [WorkoutRow] = [] // newest-first
    /// #today-hosted-cards: the shared SleepModel that backs every SleepModel-derived hosted sleep card
    /// (Stages vs typical today; more to follow). Built ONCE in `load()` from the SAME inputs the Sleep tab
    /// uses (`SleepModel.build`), and only when a sleep-origin card is actually hosted — so a Today with no
    /// hosted sleep card pays none of the extra Repository work. nil until (and unless) it's built.
    @State private var hostedSleepModel: SleepModel? = nil

    // #2040: today's scored stress for the hosted curve card. Loaded only when that card is hosted, the
    // same "hosting none pays nothing" rule the sleep model follows. `StressDayCurve` self-gates on a
    // cheap heart-rate fingerprint and memoises, so the widget, this shell and the other Today view all
    // share one computation rather than scoring the day three times.
    @State private var hostedStressHours: [DaytimeStress.HourPoint] = []
    /// The hosted Asleep-duration card's data, built in load() (only while that card is hosted) instead of
    /// re-walking `repo.days` on every render. nil → the card builds it live, exactly as before.
    @State private var hostedAsleepDuration: AsleepDurationData? = nil

    // sheets / expanders
    @State private var guideSection: ScoreSection?
    @State private var customizationDestination: TodayCustomizationDestination?
    /// #1862: the optional Coach launcher sheet. Presentation state only — opening it requests nothing.
    @State private var showCoachLauncher = false
    @State private var showSettings = false
    @State private var synthesisExpanded = false
    @State private var showLiveSession = false

    /// Live Sessions (silent guardian) beta gate — the SAME key the Settings toggle writes. Default ON
    /// (the entry is BETA-labelled in-UI); off removes the Start-session control entirely.
    @AppStorage(LiveSessionPrefs.betaKey) private var liveSessionsBeta = true
    // #today-layout (parity with Android): the user-chosen section order, persisted under the byte-identical
    // "today.sectionOrder" key the Android TodayLayoutPrefs uses. Reordered via the Arrange sheet (native
    // drag-to-reorder rows); every section always renders (decode inserts a missing one at its default spot).
    @AppStorage(TodayLayoutPrefs.orderKey) private var sectionOrderRaw = ""
    @AppStorage(TodayLayoutPrefs.hiddenKey) private var hiddenSectionsRaw = ""
    private var sectionOrder: [TodaySection] {
        TodayLayoutPrefs.visibleOrder(orderRaw: sectionOrderRaw, hiddenRaw: hiddenSectionsRaw)
    }
    // #430 parity: the Key-Metrics grid honours the SAME editor selection/order + Detailed-tiles switch as
    // Android (byte-identical @AppStorage keys). `kSparks` holds the trailing-30-day series the detailed
    // tiles graph (keyed by metric-catalog key), filled by the loader alongside everything else.
    @AppStorage(KeyMetricPrefs.layoutKey) private var keyMetricsRaw = ""
    @AppStorage("today.keyMetricsDetailed") private var keyMetricsDetailed = false
    /// The detailed graphs' trailing window — 1 week / 2 weeks / 1 month (shared key with Android). The
    /// loader banks a day-keyed 30-day superset; render filters down, so a window change applies instantly.
    @AppStorage("today.keyMetricsWindowDays") private var keyMetricsWindowDays = 14
    @State private var kSparks: [String: [(String, Double)]] = [:]
    private var enabledKeyMetrics: [KeyMetric] { KeyMetricPrefs.decodeEnabled(keyMetricsRaw) }

    /// #1001: TODAY's in-progress Effort, scored live in `load()` over the same window this view already
    /// resolves for its other reads. nil for a navigated past day, and nil when the scorer has too few
    /// readings — every Effort read-out then falls back to the stored row rather than a fabricated value.
    @State private var liveTodayStrain: Double?

    // day navigation (0 = today, 1 = yesterday, …)
    @State private var selectedDayOffset = 0
    @State private var showDayPicker = false

    // PERF: the body was rescanning repo.days (599 days) ~23× per pass for displayDay and ~3× for
    // readiness on EVERY re-render (every HR notify, every canvas frame that invalidates, every scroll).
    // Resolve both ONCE per data/day change in load() and read the cache in body (O(1)).
    @State private var cachedDisplayDay: DailyMetric?
    @State private var cachedReadiness: ReadinessEngine.Readiness?
    /// The recovery-INDEPENDENT prior-day vitals carry (HRV / RHR / respiratory), resolved ONCE in load()
    /// alongside cachedDisplayDay. Fixes the v8 rollover blank: after 04:00, before tonight's sleep scores,
    /// today's row has no vitals yet, so these fall back to the last night that recorded them. Never
    /// resolved in body — body rescans repo.days ~23× per pass, and this cache keeps that read O(1).
    @State private var cachedVitalsDay: DailyMetric?
    @State private var cachedRespDay: DailyMetric?
    @State private var cachedHrvDay: DailyMetric?
    @State private var cachedRestingHrDay: DailyMetric?
    @State private var cachedSkinTempReadingDay: DailyMetric?
    /// The Charge hero's resolved state (#543 carry + the honest label), resolved ONCE in load() alongside
    /// the other caches. It composes `TodayView.lastScoredRecoveryDay`, which is O(days) — exactly the scan
    /// this cache exists to keep out of body. Never resolved in body.
    @State private var cachedChargeDisplay: ChargeDisplay = .noData
    /// The summary card's two history scans (the calibration-reason HRV coverage and the stale-nights
    /// count behind `synthLine`), resolved in load() next to `cachedChargeDisplay` instead of mapping
    /// `repo.days` twice per render. Keyed on the logical day it was computed for: after a rollover with
    /// no reload yet, the readers fall back to computing live, so the values never differ from before.
    @State private var cachedSummaryHistory: SummaryHistoryCache?
    /// Flips true once the first load() completes. Until then the hero gauges + sky render STATIC so the
    /// launch data-churn (refresh publish + BLE/HR notifies) isn't fighting 4 live canvases + CoreMotion.
    @State private var dataLoaded = false

    // Custom liquid pull-to-refresh: a vessel that FILLS as you drag, releases into a refresh (replaces
    // the system spinner). Driven by the scroll's top overscroll offset. The offset lives in its own tiny
    // observable (held, NOT observed, here) so a pull re-renders only `LiquidRefreshIndicator`, which is
    // the one view that observes it — not the whole of Today on every frame of the drag.
    @State private var pull = LiquidPullOffset()
    @State private var refreshArmed = false
    @State private var refreshing = false
    @State private var pullHaptic = 0
    private let pullThreshold: CGFloat = 80

    // The trailing header-control cluster's measured width (the day title's fade-mask reserve) is owned by
    // `LiquidHeaderTitleRow`, so the sync capsule expanding re-renders only that row, not all of Today.

    /// Mock Vitality purple (#9b7bff) has no exact StrandPalette token in this theme.
    private let liquidPurple = Color(.sRGB, red: 0x9b / 255, green: 0x7b / 255, blue: 0xff / 255, opacity: 1)
    /// The liquid heart pink shared with the sync indicator and LiquidThread.
    private let liquidHeart = StrandPalette.liquidHeart
    /// Hero / session-start chrome uses theme-aware `NoopPanelSurface` (design-system surfaces that
    /// flip with Light/Dark). Upstream #1160/#1161 moved the classic RoundedRectangle hero onto
    /// `StrandPalette.heroFill` / `heroBorder` for the same theme-aware goal; #1068 keeps the panel
    /// surface treatment while preserving that Light/Dark readability.
    /// "Card transparency" (0–100, default 100): fades every liquid card surface here — the hero, the
    /// session-start row, the metric tiles and the `card` helper — in lockstep with the frosted cards.
    /// Content sits above the surface so it stays readable. Mirrors Kotlin `NoopPrefs.cardOpacityPercent`.
    @AppStorage(CardAppearancePrefs.opacityKey) private var cardOpacityPercent = CardAppearancePrefs.defaultPercent
    private var cardOpacity: Double { max(0, min(1, Double(cardOpacityPercent) / 100)) }
    /// "Sky behind cards" (default ON): extend the day-cycle sky behind the WHOLE scroll so the
    /// Card-transparency slider reveals it under every card. User-toggleable. Mirrors Kotlin `NoopPrefs.skyBehindCards`.
    @AppStorage(SkyBehindCardsPrefs.enabledKey) private var skyBehindCards = true
    /// Day-cycle scene backdrop (#698). Default ON. When off, the liquid Today drops the sky for the plain
    /// dark canvas — parity with Android and the classic TodayView, which already honour this pref. Mirrors
    /// Kotlin `NoopPrefs.showDayCycleBackground`.
    @AppStorage(SceneBackgroundPrefs.enabledKey) private var showDayCycleBackground = true
    /// Custom background image (#custom-background): when active it overrides the sky in the backdrop below.
    @ObservedObject private var backgroundStore = BackgroundImageStore.shared

    // MARK: - Day navigation (ported from classic Today: swipe + calendar, day-keyed reads)

    /// The logical day the selector resolves to (offset 0 = today's logical day, rolls at 04:00).
    private var selectedLogicalDay: Date {
        let base = Repository.logicalDay(Date())
        return Calendar.current.date(byAdding: .day, value: -selectedDayOffset, to: base) ?? base
    }
    /// The day key the day-scoped read-outs key on. At offset 0 follows repo.today?.day.
    private var selectedDayKey: String {
        if selectedDayOffset == 0, let todayKey = repo.today?.day { return todayKey }
        return Repository.localDayKey(selectedLogicalDay)
    }
    /// The DailyMetric shown for the selected day — read from the cache resolved in load() (was an
    /// O(days) `.last(where:)` scan referenced ~23× per body pass; now O(1)).
    private var displayDay: DailyMetric? { cachedDisplayDay }
    /// The prior-day vitals carry (see `cachedVitalsDay`), read O(1) from the cache. Non-nil only at
    /// offset 0 (today); a navigated past day carries nothing (its own row is the whole story).
    private var vitalsDay: DailyMetric? { cachedVitalsDay }
    /// The prior-day RESPIRATORY carry (#1331): staleness-bounded, so a recent missed night reads the last
    /// real value while a weeks-old one honestly shows "No Data". Non-nil only at offset 0.
    private var respDay: DailyMetric? { cachedRespDay }

    /// PER-FIELD HRV / resting-HR carries (#1842), read O(1) from the cache like `vitalsDay`. `vitalsDay`'s
    /// predicate is an OR across HRV / resting-HR / respiratory, so it resolves the freshest row with ANY of
    /// them — a respiratory-only row blanks HRV and Resting HR on both the vitals card and the Key Metrics
    /// tiles. Twins of `DailyMetric.lastHrvDay` / `lastRestingHrDay`; mirror the Android per-field rows.
    private var hrvDay: DailyMetric? { cachedHrvDay }

    private var restingHrDay: DailyMetric? { cachedRestingHrDay }

    /// The skin-temp reading these cards LEAD with (#1844): today's row if it holds either number, else the
    /// vitals carry, else the freshest prior row with either. Both numbers come off the SAME row, so an
    /// absolute is never paired with another night's deviation. Twin of `TodayView.skinTempLeadReading`.
    private var skinTempLeadReading: SkinTempDisplay.Reading? {
        let row = [displayDay, vitalsDay, cachedSkinTempReadingDay]
            .compactMap { $0 }
            .first { $0.skinTempC != nil || $0.skinTempDevC != nil }
        return SkinTempDisplay.leadReading(absC: row?.skinTempC, devC: row?.skinTempDevC,
                                           prefer: SkinTempDisplay.Kind(rawValue: skinTempDisplayRaw) ?? .absolute)
    }
    /// The Charge hero's resolved state (see `cachedChargeDisplay`), read O(1) from the cache.
    private var chargeDisplay: ChargeDisplay { cachedChargeDisplay }

    /// The actual O(days) resolution. Offset 0 prefers live repo.today; past offsets look up. Run ONCE
    /// per data/day change from load(), never from body.
    private func resolveDisplayDay() -> DailyMetric? {
        if selectedDayOffset == 0 {
            return repo.today ?? repo.days.last(where: { $0.day == selectedDayKey })
        }
        return repo.days.last(where: { $0.day == selectedDayKey })
    }
    /// How far back navigation can go (whole days from the earliest banked day to today).
    private var earliestDayOffset: Int {
        Self.maxDayOffset(earliestDayKey: repo.freshness.earliestDay,
                          todayKey: Repository.logicalDayKey(Date()))
    }
    /// The big header title: Today / Yesterday / weekday for older days.
    private var dayTitle: String {
        switch selectedDayOffset {
        // #1013: these must localize — the header showed English "Today"/"Yesterday"/weekday even when the
        // system UI (tab bar etc.) was another language. "Today"/"Yesterday" go through String(localized:)
        // (matching the classic TodayView.dayNavLabel), and the weekday name is formatted in the user's
        // locale, not the en_US_POSIX one used only for machine day-keys.
        case 0: return String(localized: "Today")
        case 1: return String(localized: "Yesterday")
        default:
            return selectedLogicalDay.formatted(.dateTime.weekday(.wide).locale(AppLanguage.activeLocale))
        }
    }
    /// Two-way binding for the graphical calendar: reads the shown day, writes back an offset.
    private var dayPickerBinding: Binding<Date> {
        Binding(
            get: { selectedLogicalDay },
            set: { newValue in
                selectedDayOffset = Self.pickedDayOffset(pickedDate: newValue,
                                                         anchorLogicalDay: Repository.logicalDay(Date()))
                showDayPicker = false
            }
        )
    }
    // THE DAY IS NO LONGER SWIPED. A horizontal flick changes the TAB here, as it does on every other
    // screen — Today was the one place where the gesture people had learned everywhere else did
    // something different, on the screen they open first. The calendar in the title still moves the day,
    // where it is a deliberate act rather than something a thumb does by accident.
    //
    // `clampedDayOffset` below stays: the picker uses it, and it is pinned by TodayDayNavClampTests.

    static func clampedDayOffset(current: Int, delta: Int, maxOffset: Int) -> Int {
        min(max(0, maxOffset), max(0, current + delta))
    }
    static func maxDayOffset(earliestDayKey: String?, todayKey: String) -> Int {
        guard let earliestKey = earliestDayKey,
              let earliest = dayKeyParser.date(from: earliestKey),
              let today = dayKeyParser.date(from: todayKey) else { return 0 }
        let gap = Calendar.current.dateComponents([.day],
                                                  from: Calendar.current.startOfDay(for: earliest),
                                                  to: Calendar.current.startOfDay(for: today)).day ?? 0
        return max(0, gap)
    }
    static func pickedDayOffset(pickedDate: Date, anchorLogicalDay: Date) -> Int {
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: pickedDate),
                                      to: cal.startOfDay(for: anchorLogicalDay)).day ?? 0
        return max(0, days)
    }
    private static let dayKeyParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Today's own horizontal gutter. See the note at the call site on why it is wider than
    /// `NoopMetrics.screenHPadding`.
    private let todayGutter: CGFloat = TelosSpace.pageGutter

    /// Scroll-to-top on an at-root Today re-tap (#198 follow-up); default 0 so macOS/other contexts stay inert.
    @Environment(\.scrollToTopSignal) private var scrollToTopSignal
    private static let topAnchorID = "liquidToday.top"
    /// The Home tab's path push (iOS tab shell only). Nil on macOS / in a sheet, where `heroTap` and
    /// `showHabitsHub` keep pushing through their `isPresented` destinations.
    @Environment(\.tabRoutePush) private var tabRoutePush
    /// The last completed `load()` / `loadCloudDay()` and the inputs it read (see the tasks in `body`).
    /// Never read in `body`, so writing them re-renders nothing.
    @State private var mainLoadStamp: TodayLoadStamp?
    @State private var cloudLoadStamp: TodayLoadStamp?
    /// What the ritual notifications were last registered against (see the rituals `.task`). Not read in `body`.
    @State private var ritualScheduleKey: String?
    /// The last completed workout-stress read and its inputs (see `loadWorkoutStress`). Not read in `body`.
    @State private var workoutStressStamp: TodayLoadStamp?
    /// How long a reload whose inputs did not change waits on a re-appearance, so the tab draws first.
    private static let staleReloadDelay: UInt64 = 350_000_000

    /// Open a route from a tap that is not a `NavigationLink`. ON THE TAB'S PATH when the shell offers one:
    /// an `isPresented` push is invisible to the path, so re-tapping Home from the screen it opened found
    /// the path empty and scrolled instead of returning home.
    private func openRoute(_ route: TabRoute) {
        if let tabRoutePush { tabRoutePush(route) } else { heroTap = route }
    }

    var body: some View {
        // HOW OFTEN THIS ACTUALLY RUNS, when the Display & Performance test mode is on — and nothing at
        // all when it is off (one Bool read). This screen's observation was narrowed deliberately (see the
        // `ble`/`coachRef` notes above), but "narrow enough" is not a property the source can state: a
        // publisher added to any of `repo` / `profile` / `router` puts a screen-sized body back on a
        // high-rate clock, and the only honest way to know is to count the passes on the device that is
        // stuttering. See `RenderTrace`.
        let _ = RenderTrace.note("LiquidTodayView")
        // THE COLUMN IS PINNED TO THE VIEWPORT, and this is a guard rather than a layout choice.
        //
        // A vertical ScrollView sizes its content column to the WIDEST child, so any one view that
        // demands more than the screen — a text measured unconstrained, a fixed-width row, a chart with
        // an intrinsic size — silently stretches every card on the screen and clips the lot at both
        // edges. That has now happened twice from two different children, and chasing the next one is
        // not a plan: the column is given the container's own width outright, so a greedy child is
        // clipped to the screen instead of taking the screen with it.
        GeometryReader { container in
        ScrollViewReader { proxy in
        ScrollView {
            VStack(spacing: 0) {
                // Zero-height scroll-to-top anchor (#198 follow-up): the target for an at-root Today re-tap.
                Color.clear.frame(height: 0).id(Self.topAnchorID)
                // Scroll-offset probe at the very top (before padding), so its minY in the scroll's
                // coordinate space reads the top OVERSCROLL: ~0 at rest, positive as you pull down.
                GeometryReader { g in
                    Color.clear.preference(key: PullOffsetKey.self,
                                           value: g.frame(in: .named(Self.pullSpace)).minY)
                }
                .frame(height: 0)

                liquidRefreshIndicator   // grows in the revealed space; a vessel filling with the pull

                VStack(alignment: .leading, spacing: TelosSpace.m) {
                    // THE TELOS HERO (docs/design-ref/telos-v2-today.jpg, 1:1, adapted to the real data): the
                    // header, LEVEL · orb · quest ring, the day / room pill row and the window pill. Pinned.
                    scene
                    // The strain/illness heads-up ("Body off baseline"), pinned so a warning can never be
                    // reordered below the fold. Renders nothing when there is no alert.
                    HealthAlertBanner()
                    // The step-calibration walk tile is off Home (owner, 2026-12: calibration done); the walk
                    // stays in Settings.
                    // THE DYNAMIC TODAY (decision 15): the wearer's Arrange order is the base; the live
                    // workout card, the evening Sleep panel, the morning quests / penalty board, the day's
                    // STATE tile and a pending trial answer are lifted above it when they matter now —
                    // see `TodayDynamicOrder`. Hidden sections are never shown.
                    ForEach(todayBlocks) { block in
                        blockView(block)
                    }
                    // Opt-in "looks like a workout?" suggestion. Self-gates on its toggle and on the
                    // detector finding an unsaved, un-dismissed window, so it renders nothing by default.
                    AutoWorkoutCard()
                    dataSourcesSection
                    // A normal end margin: the shell reserves the floating tab bar's inset on every tab
                    // (`TelosTabBarMetrics.contentInset`), so the old 90 pt clearance is not needed here.
                    Color.clear.frame(height: TelosSpace.xl)
                }
                // A block moving between positions settles (a cross-fade under Reduce Motion / Low Power).
                // Only the order's ids are watched, so nothing else on the screen animates through this.
                .animation(poseStill ? TelosMotion.fade : TelosMotion.settle, value: todayBlocks.map(\.id))
                // The V2 page gutter (16). This was NOT what made Today too wide — that was the mission
                // marquee measuring its text unconstrained; the column pin below guards against the next one.
                .padding(.horizontal, todayGutter)
                .padding(.top, 8)
            }
            // See the note at the top of `body`. `width:`, not `maxWidth:` — a maximum still lets a
            // child propose more and win; a fixed width is the only form the child cannot argue with.
            // LEADING, not the default centre. A child that still insists on more width than this
            // (see `MissionMarqueeView` for the one that did) is then clipped at the RIGHT edge with
            // everything else where it belongs — rather than centred, which pushes the left half of
            // every card off the screen and leaves Today looking empty.
            .frame(width: container.size.width, alignment: .leading)
            #if os(macOS)
            // Keep the phone-shaped column readable + centred on the wide mac detail pane. The sky is a
            // ScrollView background (full-bleed), so constraining the content column here doesn't touch it.
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            #endif
        }
        .tabBarClearance()   // ends above the floating tab bar
        .coordinateSpace(name: Self.pullSpace)
        .refreshable { await pullRefresh() }
        #if os(iOS)
        // #697 parity: ScreenScaffold already stops a vertical scroll from drifting/bouncing the
        // screen left-right on every other tab. Liquid Today runs its own ScrollView (not
        // ScreenScaffold) and never got the fix, so it was the one screen left with the spurious
        // horizontal rubber-band/swipe. `.basedOnSize` only permits horizontal bounce when content
        // genuinely overflows the width (it does not here, the column is width-capped), so this
        // brings Today's scroll behaviour in line with the rest of the app without touching the
        // vertical pull-to-refresh gesture above.
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        #endif
        .onPreferenceChange(PullOffsetKey.self) { handlePull($0) }
        // The sky is a FIXED full-bleed backdrop drawn behind the scroll content, edge-to-edge under the
        // status bar. A ScrollView background does not scroll with the content, so pulling down never
        // moves the sky (the exact behaviour the scaffold uses on the classic Today).
        .background(alignment: .top) {
            ZStack(alignment: .top) {
                StrandPalette.surfaceBase
                // Custom background image (#custom-background): a picked photo OVERRIDES the sky, filling
                // the whole backdrop (same cached image as every other tab, so it's seamless).
                if backgroundStore.isActive {
                    BackgroundImageBackdrop()
                }
                // Day-cycle scene (#698): the sky only paints when the toggle is ON AND no custom image is
                // active; off = the plain surfaceBase canvas above (parity with Android + classic TodayView).
                else if showDayCycleBackground {
                    // Reduce-motion (and low-power) users get the same sky posed still — no twinkle/breath.
                    // Also static until the first data load settles, so launch isn't fighting a live sky too.
                    // "Sky behind cards" (opt-in): fill the whole backdrop with a softer settle so the sky
                    // reads under every card, instead of the default 340 top band that dissolves to canvas.
                    Group {
                        if poseStill || !dataLoaded { LiquidSkyStatic(hour: liveHour, settleStrength: skyBehindCards ? 0.78 : 1) }
                        else { LiquidSky(hour: liveHour, settleStrength: skyBehindCards ? 0.78 : 1) }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: skyBehindCards ? nil : 340, alignment: .top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .ignoresSafeArea()
        }
        // A light tick when the day changes — the day nav should feel physical ("every tiny little
        // thing"). The swipe that used to drive it is gone; the calendar pick remains.
        .liquidSelectionHaptic(trigger: selectedDayOffset)
        // A firm tick when the pull passes the release threshold (the custom liquid refresh).
        .liquidMediumHaptic(trigger: pullHaptic)
        // hydrationSeq joins the id so logging a drink re-reads the card immediately, the same trigger set
        // classic TodayView's reloadHydration() uses.
        //
        // NOT ON EVERY RE-APPEARANCE. A `.task` restarts each time the view comes back — every pop from a
        // pushed screen and every switch back to Home — and `load()` is a few hundred lines of store reads
        // and history scans that land on the main actor as the push/pop animation is running, then
        // re-render the whole screen. The same inputs loaded under a minute ago are skipped
        // (`reappearLoadIsFresh`); any change of input — data, day, hosted cards, profile — still loads at
        // once, and so does the pull to refresh.
        .task(id: "\(repo.refreshSeq)-\(selectedDayOffset)-\(repo.hydrationSeq)-\(hydrationEnabled)-\(dayCycleModeRaw)") {
            let gate = mainLoadGateKey
            guard !Self.reappearLoadIsFresh(mainLoadStamp, key: gate) else { return }
            // Same inputs, only aged (a switch back to Home): let the tab draw before the reload lands.
            if mainLoadStamp?.key == gate {
                try? await Task.sleep(nanoseconds: Self.staleReloadDelay)
                guard !Task.isCancelled else { return }
            }
            await load()
            if !Task.isCancelled { mainLoadStamp = TodayLoadStamp(key: gate, at: Date()) }
        }
        // The cloud read is keyed SEPARATELY from `load()`, on its own tick, because a WHOOP sync lands
        // without bumping `refreshSeq` — the first cut keyed the hero on the day alone and the rings
        // stayed blank until something else happened to reload the screen. Same re-appearance rule.
        .task(id: "\(selectedDayKey)-\(repo.whoopCloudSeq)") {
            let gate = "\(selectedDayKey)-\(repo.whoopCloudSeq)|\(profile.age)|\(profile.sex)|\(profile.waistCm)"
            guard !Self.reappearLoadIsFresh(cloudLoadStamp, key: gate) else { return }
            if cloudLoadStamp?.key == gate {
                try? await Task.sleep(nanoseconds: Self.staleReloadDelay)
                guard !Task.isCancelled else { return }
            }
            await loadCloudDay()
            if !Task.isCancelled { cloudLoadStamp = TodayLoadStamp(key: gate, at: Date()) }
        }
        // THE OPTIMUM, checked whenever the day's effort or its ceiling moves.
        .task(id: "\(Int(heroEffort ?? -1))-\(Int(optimalStrainCeiling ?? -1))-\(selectedDayOffset)") {
            checkOptimum()
        }
        #if os(iOS)
        // THE LOCK-SCREEN STRIP shows exactly what this screen shows: the step count, the hero's Effort
        // (fill, text on the wearer's scale, target mark) — handed over whenever they change, debounced
        // by the task restarting, rather than re-derived by the widget publisher on its own.
        .task(id: stripFiguresKey) {
            guard selectedDayOffset == 0 else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await WidgetSnapshot.publishTodayFigures(
                day: selectedDayKey,
                steps: stepCount.map { Int($0.rounded()) },
                effort: heroEffort,
                effortDisplay: heroEffortText,
                target: optimalStrainCeiling.map { Int(StrainCalibration.effort100(strain21: $0).rounded()) })
        }
        #endif
        // THE THREE SLOTS. Registered once, then run on appearance for any slot whose time has passed
        // and which has not run today — see `DayRitualScheduler` on why the generation happens here
        // rather than in the notification body.
        .task {
            // Re-registered only when what `schedule()` registers against has moved (day, permission, a
            // scored day, the switches, the morning anchor), not on every switch back to Home.
            let now = Date()
            let delivers = NotificationPermission.delivers(await NotificationPermission.status())
            let day: String = Repository.localDayKey(now)
            let switches: [Bool] = DayRitual.allCases.map { DayRitualScheduler.isEnabled(slot: $0) }
            let scored: Bool = DayRitualScheduler.hasScoredDay
            let anchor: Int = DayRitualScheduler.morningMinute(on: now)
            let scheduleKey = "\(day)|\(delivers)|\(scored)|\(switches)|\(anchor)"
            if scheduleKey != ritualScheduleKey {
                await DayRitualScheduler.schedule()
                if !Task.isCancelled { ritualScheduleKey = scheduleKey }
            }
            await runDueRituals()
        }
        .sheet(item: $ritual) { RitualSheetView(result: $0) }
        // THE DYNAMIC ORDER's inputs, each de-duplicated so only a real change re-renders Today.
        .onReceive(workoutActivePublisher) { active in
            if active != workoutActive { workoutActive = active }
        }
        .onReceive(QuestPenaltyStore.shared.$ledger) { ledger in
            let open = MissionsFeature.enabled
                && QuestPenaltyBoard.hasContent(ledger: ledger, today: DailyMissionStore.dayKey())
            if open != penaltyOpen { penaltyOpen = open }
        }
        .onReceive(HabitTrialQuestBridge.shared.$pendingAnswerQuestId) { id in
            let pending = id != nil
            if pending != trialAnswerPending { trialAnswerPending = pending }
        }
        // The clock half: once a minute while Today is in front, writing only when the order would move.
        // Not a frame clock — a sleeping task (cancelled with the scene phase / the view).
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                refreshDynamicClock()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        // A ring tap pushes its own screen. `isPresented` rather than `navigationDestination(item:)`,
        // which needs macOS 14 and this target is 13.
        .navigationDestination(
            isPresented: Binding(get: { heroTap != nil }, set: { if !$0 { heroTap = nil } })
        ) {
            heroTapDestination
        }
        // The Habits hub — its primary entry on Today sits beside the quest strip (decision 3).
        .navigationDestination(isPresented: $showHabitsHub) {
            HabitsHubView().environmentObject(requireAppModel(appModelRef))
        }
        // The Level timeline, from the hero's LEVEL block — the same sheet the level strip's radar opens.
        .sheet(isPresented: $showLevelTimeline) {
            LevelTimelineSheetView(model: LevelBarModel.shared, repo: repo)
                .environmentObject(coach)
        }
        .sheet(item: $guideSection) { section in
            NavigationStack { ScoringGuideView(initialSection: section, onClose: { guideSection = nil }) }
        }
        .sheet(item: $customizationDestination) { destination in
            TodayCustomizationSheet(
                initialDestination: destination,
                sectionOrderRaw: $sectionOrderRaw,
                hiddenSectionsRaw: $hiddenSectionsRaw,
                keyMetricsRaw: $keyMetricsRaw,
                keyMetricsDetailed: $keyMetricsDetailed,
                keyMetricsWindowDays: $keyMetricsWindowDays,
                dashboardCardsRaw: $dashboardCardsRaw,
                hostedCardsRaw: $hostedCardsRaw
            )
        }
        .sheet(isPresented: $showBedroomSettings) {
            NavigationStack { BedroomClimateSettingsView() }
        }
        .sheet(isPresented: $showCoachLauncher) {
            CoachLauncherSheet()
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                SettingsView()
                    .background(StrandPalette.surfaceBase.ignoresSafeArea())
                    .liquidSheetDoneChrome { showSettings = false }
            }
        }
        // Live Session (silent guardian, beta): the in-session screen owns the whole display — full
        // screen on iOS (nothing should compete with the ring mid-workout), a sheet on macOS where
        // fullScreenCover doesn't exist.
        .liveSessionCover(isPresented: $showLiveSession)
        #if os(macOS)
        // Hide the mac window toolbar's vibrant material so the full-bleed day-of-sky reads dark + edge-to-edge
        // at the top instead of the white scroll-under-titlebar wash.
        .toolbarBackground(.hidden, for: .windowToolbar)
        #endif
        #if os(iOS)
        // Scroll-to-top on an at-root Today re-tap (#198 follow-up); iOS-only — the tab shell is the only driver.
        .onChange(of: scrollToTopSignal) { _, _ in
            withAnimation(.easeOut(duration: 0.35)) { proxy.scrollTo(Self.topAnchorID, anchor: .top) }
        }
        #endif
        }
        }   // GeometryReader — see the column pin at the top of `body`
    }

    // MARK: - Liquid pull-to-refresh

    static let pullSpace = "liqTodayScroll"

    /// Reserves the revealed space at the top and shows a vessel that fills with the pull, then sloshes
    /// while the refresh runs. A plain computed property (not a LiveState-isolated leaf) — it doesn't read
    /// LiveState itself, so it's cheap to re-evaluate as part of the main body. It hands the actual
    /// visibility decision to `LiquidRefreshIndicator` below, which DOES own LiveState.
    private var liquidRefreshIndicator: some View {
        LiquidRefreshIndicator(pull: pull, pullThreshold: pullThreshold, refreshing: refreshing,
                               liquidHeart: liquidHeart)
    }

    /// Arm the refresh once the pull passes the threshold; FIRE it when the finger releases (the pull
    /// springs back toward zero). Guarded so it can't double-fire or re-trigger mid-refresh.
    private func handlePull(_ y: CGFloat) {
        // THE OFFSET NOW ONLY DRAWS. The refresh itself is `.refreshable` — see `pullRefresh`. What is
        // left here grows the liquid vessel with the pull, which is decoration and nothing more.
        //
        // AND IT WRITES ONLY WHEN IT CHANGES. This fires on every frame of every scroll, and `pullY` is
        // state on the whole of Today: assigning it — even the same 0 — re-evaluated the entire screen
        // body sixty times a second while scrolling down the column, which is the stutter. Scrolling
        // through the content is a negative offset that clamps to 0, so it now writes nothing at all.
        let clamped = max(0, y)
        guard clamped != pull.y else { return }
        pull.y = clamped
    }

    /// The refresh a pull asks for.
    ///
    /// THROUGH `.refreshable`, like every other tab, rather than through a hand-built gesture. The
    /// custom arm-and-release read the pull from a scroll-offset preference and fired when the offset
    /// sprang back below six points; that preference does not arrive reliably while the scroll view is
    /// rubber-banding, so on Today — the one screen that built its own — the pull did nothing, while
    /// the same gesture refreshed every tab built on the scaffold. The system's refresh cannot miss the
    /// release, and it holds its spinner until the work is actually done.
    ///
    /// The strap leg stays conditional (#1748): `syncNow()` is only asked when the strap can offload,
    /// but the gesture itself is never withheld — the cloud sync and the re-read are up-to-date-ness
    /// the strap has no part in.
    private func pullRefresh() async {
        pullHaptic &+= 1
        refreshing = true
        // #334 (iOS twin of Android #426): a pull requests a fresh strap history offload, not just a UI
        // reload. syncNow() is internally gated, so a pull while disconnected or mid-offload no-ops.
        if ble.state.historyReady { ble.syncNow() }
        // The clouds too, FORCED: a deliberate pull is the one case the staleness gate must not stop.
        await repo.refreshEverything(force: true)
        await load()
        await loadCloudDay()
        await refreshPlatformHealth()
        withAnimation(.easeOut(duration: 0.25)) { refreshing = false }
        // A soft landing when the pull has finished: the day is fresh.
        TelosHaptics.play(.settle, action: "home.pullDone")
    }

    // MARK: - Scene (the Telos hero)

    /// THE HERO, top to bottom: the header (wordmark centred, controls either side), the LEVEL block · life
    /// orb · quest ring, the "Today · date | temperature | humidity" pill row and the window-advice pill.
    /// The REST / CHARGE / EFFORT panel, the compact strip and TODAY'S MISSION follow as the `.hero` and
    /// `.dailyMission` sections, so Arrange / Customise keep working on them.
    private var scene: some View {
        VStack(spacing: TelosSpace.m) {
            VStack(spacing: TelosSpace.xs) {
                ZStack {
                    // "T E L O S", centred, with its tap easter egg. BEHIND the controls, so the sync ring
                    // expanding into a capsule mid-sync draws over the word rather than under it.
                    LiquidWordmark()
                    // The controls either side of the wordmark. The top-right ring is the strap charge +
                    // sync ring (`LiquidBatteryButton` → Devices) — the reference's small ring button;
                    // profile → Settings, Customise and Quick actions keep their places in the cluster.
                    HStack(spacing: headerClusterSpacing) {
                        profileButton
                        customizeButton
                        Spacer(minLength: 0)
                        LiquidAddButton()
                        LiquidBatteryButton()
                    }
                }
                // (The "BIOLOGICAL OPTIMIZATION ENGINE" subline is gone: owner, 2026-12.)
            }
            // LEVEL with the quest ring under it · the pentagon of the five parts.
            HomeLevelOrbRow(repo: repo, refreshTick: repo.refreshSeq,
                            onOpenLevel: { showLevelTimeline = true })
            // "date | steps | temperature | humidity". The date segment is the day picker (the old title's
            // calendar); the steps are the steps tile's own figure; the room figures come from the bedroom
            // sensor, else the outdoor forecast.
            HomeContextPillRow(dateText: pillDateText,
                               steps: stepsSource?.steps,
                               stepsEstimated: stepsSource.map { !$0.isMeasured } ?? false,
                               weather: weather,
                               onPickDay: { showDayPicker = true })
                .popover(isPresented: $showDayPicker) {
                    DatePicker("", selection: dayPickerBinding, in: ...Repository.logicalDay(Date()),
                               displayedComponents: [.date])
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .padding(12)
                        .frame(minWidth: 320, minHeight: 360)
                        .liquidPopoverAdaptation()
                }
            // The window advice (the old room chip's), as the glowing pill. Tap → the room screen.
            HomeWindowAdvicePill(onSetUp: { showBedroomSettings = true })
        }
    }

    /// Profile pic (the one set in Settings) → opens Settings.
    private var profileButton: some View {
        Button { showSettings = true } label: {
            Color.clear.frame(
                width: NoopMetrics.compactControlSize,
                height: NoopMetrics.compactControlSize
            )
        }
        .nativeLiquidGlassHeaderButton()
        .overlay {
            GeometryReader { proxy in
                let diameter = min(proxy.size.width, proxy.size.height)
                ProfileAvatarView(imageData: profile.avatarImageData, size: diameter)
                    .frame(width: diameter, height: diameter)
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
            .allowsHitTesting(false)
        }
        .nativeLiquidGlassPhotoFinish()
        .accessibilityLabel("Profile and settings")
    }

    /// One entry point for section order/visibility and both nested card editors.
    private var customizeButton: some View {
        Button { customizationDestination = .today } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(StrandPalette.textPrimary)
                .frame(
                    width: NoopMetrics.compactControlSize,
                    height: NoopMetrics.compactControlSize
                )
        }
        .nativeLiquidGlassHeaderButton()
        .accessibilityLabel("Customize Today")
    }

    /// "Tue, Sep 29" — the pill row's short date, in the wearer's locale.
    private var pillDateText: String {
        selectedLogicalDay.formatted(
            .dateTime.weekday(.abbreviated).month(.abbreviated).day().locale(AppLanguage.activeLocale))
    }

    /// Today's Effort target (the top of the band this morning's Charge suggests) on the 0–100 axis.
    private var effortTarget100: Double? {
        optimalStrainCeiling.map { StrainCalibration.effort100(strain21: $0) }
    }

    /// The compact strip under the rings: skin temperature · HRV · UV index. "—" when absent.
    private var stripItems: [HomeStripItem] {
        let hrv = displayDay?.avgHrv ?? hrvDay?.avgHrv
        // A carried value names its night (both carries are unbounded), as the vitals card's footnote does.
        let anchorKey: String = displayDay?.day ?? selectedDayKey
        let hrvCarry: DailyMetric? = (displayDay?.avgHrv == nil && hrvDay?.avgHrv != nil) ? hrvDay : nil
        // Resting HR under the HRV (owner, 2026-12), from the same night or, carried, from its own.
        let rhr = displayDay?.restingHr ?? restingHrDay?.restingHr
        let rhrCarry: DailyMetric? = (displayDay?.restingHr == nil && restingHrDay?.restingHr != nil) ? restingHrDay : nil
        let vitalsCarry: DailyMetric? = [hrvCarry, rhrCarry].compactMap { $0 }.min { $0.day < $1.day }
        let skinRow: DailyMetric? = [displayDay, vitalsDay, cachedSkinTempReadingDay]
            .compactMap { $0 }
            .first { $0.skinTempC != nil || $0.skinTempDevC != nil }
        let skinCarry: DailyMetric? = (skinRow?.day ?? anchorKey) < anchorKey ? skinRow : nil
        // UV is "now": shown for today only, never under a past day's numbers.
        let uvWeather = selectedDayOffset == 0 ? weather : nil
        return [
            HomeStripItem(id: "skin", label: String(localized: "Skin Temp"),
                          value: TodayView.skinTempCardValue(reading: skinTempLeadReading,
                                                             fahrenheit: temperatureUnit == .fahrenheit),
                          detail: skinCarry.map { TodayView.carriedCaption(priorDayKey: $0.day, todayKey: anchorKey) },
                          glyph: "thermometer.medium", tint: TelosColor.mint, route: .metric("skin_temp")),
            HomeStripItem(id: "hrv", label: "HRV",
                          value: hrv.map { "\(Int($0.rounded())) ms" } ?? TelosType.absent,
                          detail: vitalsCarry.map { TodayView.carriedCaption(priorDayKey: $0.day, todayKey: anchorKey) },
                          secondLabel: "RHR",
                          secondValue: rhr.map { "\(Int($0)) bpm" } ?? TelosType.absent,
                          glyph: "waveform.path.ecg", tint: TelosColor.mint, route: .metric("hrv")),
            HomeStripItem(id: "uv", label: String(localized: "UV Index"),
                          value: uvWeather.map { String(format: "%.1f", $0.uvIndex) } ?? TelosType.absent,
                          detail: uvWeather.map { String(format: String(localized: "peak %.1f"), $0.uvPeak) },
                          glyph: "sun.max", tint: TelosColor.mint),
        ]
    }

    // MARK: - Blocks (the dynamic order's renderer)

    /// The blocks to render, top to bottom — the wearer's order plus what matters now.
    private var todayBlocks: [TodayBlock] {
        TodayDynamicOrder.blocks(base: sectionOrder, context: dynamicContext)
    }

    private var dynamicContext: TodayDynamicContext {
        TodayDynamicContext(minuteOfDay: orderMinute,
                            windDownStartMinute: windDownStartMinute,
                            morningFlowDone: morningFlowDone,
                            workoutActive: workoutActive,
                            penaltyOpen: penaltyOpen,
                            trialAnswerPending: trialAnswerPending,
                            isToday: selectedDayOffset == 0)
    }

    /// Whether AppModel has an active workout, as a de-duplicated stream (the shell's pattern).
    private var workoutActivePublisher: AnyPublisher<Bool, Never> {
        guard let model = resolvedAppModel(appModelRef) else { return Empty().eraseToAnyPublisher() }
        return model.$activeWorkout.map { $0 != nil }.removeDuplicates().eraseToAnyPublisher()
    }

    /// Re-read the clock half of the dynamic order. Writes only what changed, and the minute only when it
    /// would move the order, so the once-a-minute tick re-renders nothing on an ordinary minute.
    private func refreshDynamicClock(now: Date = Date()) {
        let cal = Calendar.current
        let minute = Self.minuteOfDay(now, calendar: cal)
        let tomorrow = cal.date(byAdding: .day, value: 1, to: now) ?? now
        // Tonight's wind-down, when the plan for the night ending tomorrow puts it on THIS evening.
        let wind = SleepScheduleProvider.shared.plan(wakingOn: tomorrow)
            .flatMap { $0.windDownDayShift == -1 ? $0.windDownStartMin : nil }
        let flowDone = Self.morningFlowDoneNow(now, calendar: cal)
        if wind != windDownStartMinute { windDownStartMinute = wind }
        if flowDone != morningFlowDone { morningFlowDone = flowDone }
        var probe = dynamicContext
        probe.minuteOfDay = minute
        if TodayDynamicOrder.phase(probe) != TodayDynamicOrder.phase(dynamicContext) { orderMinute = minute }
    }

    /// Minutes past local midnight.
    nonisolated static func minuteOfDay(_ date: Date, calendar: Calendar = .current) -> Int {
        calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    }

    /// Whether this morning's flow has run today (past 04:00 and no longer due).
    nonisolated static func morningFlowDoneNow(_ date: Date, calendar: Calendar = .current) -> Bool {
        calendar.component(.hour, from: date) >= LevelDayFreeze.earliestHour
            && !LevelDayFreeze.morningDue(now: date, calendar: calendar)
    }

    @ViewBuilder
    private func blockView(_ block: TodayBlock) -> some View {
        switch block {
        case .liveWorkout:
            // #105: the live "workout in progress" card — first of everything while a workout runs, and
            // a tap straight through to Live.
            ActiveWorkoutIndicatorSection()
        case .eveningSleep:
            // The SLEEP package's evening panel (tonight's bedtime target, wind-down, caffeine cut-off,
            // the room, the light plan, debt pay-back) — on top of Today from the evening to the morning.
            EveningSleepPanel()
        case .trialAnswer:
            // Today's trial assignment waiting for its one answer, directly under the quest chips.
            HabitTrialTodayCard()
        case .section(let section):
            sectionView(section)
        }
    }

    @ViewBuilder
    private func sectionView(_ section: TodaySection) -> some View {
        switch section {
        case .hero:
            heroCard
            // The glass strip of three compact metrics under the rings.
            HomeVitalsStrip(items: stripItems)
        case .liveSession: if liveSessionsBeta { liveSessionStartRow }
        case .synthesis:
            synthesisSection
            // The mission has its own card (`.dailyMission`). Only when the wearer hid that card does it
            // fall back to still text under the STATE card, so it is never lost.
            if MissionsFeature.enabled, selectedDayOffset == 0, !sectionOrder.contains(.dailyMission),
               let mission = dailyMission {
                missionNote(mission)
            }
        case .keyMetrics: keyMetricsSection
        case .workouts: lastWorkoutsSection
        case .heartRate: heartRateSection
        case .recoveryVitals: recoveryVitalsSection
        // THE QUESTS BEING CARRIED, with the penalty board on top (QuestStripView). Today only: a quest
        // has a clock on it. Off with missions (`MissionsFeature`). The Habits hub entry is off Home
        // (owner, 2026-12); Habits stays reachable from More.
        case .quests:
            if MissionsFeature.enabled, selectedDayOffset == 0 {
                QuestStripView()
            }
        case .streaks: if selectedDayOffset == 0 { StreakStripView(streaks: streaks) }
        // TODAY'S MISSION, the reference's glass card with its round chevron. Today only, and only once
        // one has been written (no empty card).
        // With missions off the slot holds the STATE card instead (owner, 2026-12): the state now, what is
        // next and the room (`HomeStateCard`). Today only.
        case .dailyMission:
            if MissionsFeature.enabled {
                if selectedDayOffset == 0, let mission = dailyMission {
                    StateMissionCard(mission: mission, navigate: { openRoute($0) })
                }
            } else if selectedDayOffset == 0 {
                HomeStateCard(workoutActive: workoutActive, onOpenRoom: { showBedroomSettings = true },
                              onOpenRoomHistory: { openRoute(.room) })
                    // What the bedroom tile used to fetch on appearance: the typical night, a fresh reading.
                    .reloadTask(id: 0) {
                        await RoomClimatePlan.refreshTypical(repo: repo)
                        if BedroomClimate.shared.isConfigured { await BedroomClimate.shared.refresh() }
                    }
            }
        // Today's stress, live, directly above the energy bar.
        case .stressEnergy:
            if selectedDayOffset == 0 {
                TodayStressTileView(dailyFallback: stress,
                                    onOpen: { openRoute(.stress) },
                                    // HEALTH_V2 H1 hand-off: a tap opens the full-screen stress diagnostic
                                    // (BREATHE / IGNORE), which the shell hosts.
                                    onDiagnostic: { LiveStressMonitor.shared.openDiagnostic() },
                                    onLive: { level, at in
                    #if os(iOS)
                    // The live read the dial shows, for the lock-screen strip too.
                    Task { await WidgetSnapshot.publishTodayStress(level, at: at) }
                    #endif
                })
                EnergyTileView(balance: energy, onOpen: { openRoute(.stress) })
            }
        // The water tile, today's macros (back on Home, owner 2026-12: the health store's diary read and a
        // CSV import, each figure tapping through to its last 30 days) and the bedroom tile (it draws
        // nothing until a sensor is set up).
        case .hydrationNutrition:
            if selectedDayOffset == 0 {
                let showsRoom = MissionsFeature.enabled || !sectionOrder.contains(.dailyMission)
                VStack(spacing: 0) {
                    HydrationTileView(
                        refreshKey: repo.nutritionSeq,
                        onOpen: { openRoute(.hydration) })
                    if showsRoom { RoomHistoryTile(isFramed: true, onOpen: { openRoute(.room) }) }
                }
                if NutritionTileView.enabled {
                    NutritionTileView(refreshKey: repo.nutritionSeq)
                }
                // The room lives in the STATE card while that card is shown; the tile only otherwise.
                if showsRoom {
                    BedroomClimateTileView(onOpen: { showBedroomSettings = true })
                }
            }
        case .yourCards: yourCardsSection
        case .menstrualCycle:
            if selectedDayOffset == 0 { MenstrualCycleHomeCard() }
        // #656: the journal widget. Hideable in Customise, which is where that choice belongs.
        case .journal: if selectedDayOffset == 0 { JournalReminderCard() }
        // #today-hosted-cards: cards the user pulled in from the Trends/Sleep tabs, in their order.
        case .addedCards: if selectedDayOffset == 0 { hostedCardsSection }
        }
    }

    /// The Habits hub's primary entry on Today, beside the quest strip (coordinator decision 3).
    private var habitsHubEntry: some View {
        Button {
            TelosHaptics.play(.select)
            if let tabRoutePush { tabRoutePush(.habits) } else { showHabitsHub = true }
        } label: {
            HStack(spacing: TelosSpace.s) {
                Image(systemName: "flask")
                    .font(TelosType.glyphRow)
                    .foregroundStyle(TelosColor.violetInk)
                Text("Habits & trials")
                    .font(TelosType.subhead.weight(.semibold))
                    .foregroundStyle(TelosColor.textPrimary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(TelosType.glyphChevron)
                    .foregroundStyle(TelosColor.textTertiary)
            }
            .padding(.horizontal, TelosSpace.l)
            .frame(minHeight: TelosSpace.hitTarget)
            .background(NoopPanelSurface(cornerRadius: TelosRadius.tile, surfaceOpacity: cardOpacity))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens the Habits hub"))
    }

    /// One-tap Live Session start (silent guardian, beta) — sits directly under the hero scores, the
    /// Charge its band is gated on. Same translucent chrome as the hero card so it reads as part of the
    /// sky scene, quiet by design.
    private var liveSessionStartRow: some View {
        Button { showLiveSession = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StrandPalette.metricCyan)
                // Theme-aware session-start chrome (#1160 parity): NoopPanelSurface + normal text
                // tokens — light ink on Dark, dark ink on Light. (Was pinned-dark + on-dark tokens.)
                Text("Start session")
                    .font(StrandFont.subhead)
                    .foregroundStyle(StrandPalette.textPrimary)
                Text("BETA")
                    .font(StrandFont.overlineScaled(8.5)).tracking(1.2)
                    .foregroundStyle(StrandPalette.textSecondary)
                    .padding(.horizontal, 8).padding(.vertical, 2.5)
                    .background(Capsule().fill(StrandPalette.surfaceInset.opacity(0.72))
                        .overlay(Capsule().strokeBorder(
                            StrandPalette.hairline,
                            lineWidth: NoopMetrics.hairlineWidth
                        )))
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StrandPalette.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(NoopPanelSurface(cornerRadius: 18, surfaceOpacity: cardOpacity))
        }
        .buttonStyle(LiquidPressStyle())
        .accessibilityLabel("Start a live session. Beta. Silent strap coaching against today's Charge.")
    }

    // MARK: - The hero
    //
    // THE THREE SCORES AS RINGS, matching the Android lane and the design the wearer asked for. The
    // Charge / Effort / Rest vessel row this replaced showed the app's OWN scoring of the same body; the
    // rings show WHOOP's, which is what the wearer reads in WHOOP's app and what they asked to see here.
    // The app's own figures did not go anywhere — they are the Key Metrics tiles and every screen below.
    //
    // A CLOUD ROW, NOT THE MERGED DAY. The merged view picks one winner per field across every source, so
    // a locally derived recovery can legitimately outrank the cloud's — which is right for the rest of the
    // app and wrong for a tile whose footer credits WHOOP by name.
    //
    // EACH RING OPENS ITS OWN THING. On Android every ring but the middle one used to land on the same
    // guide page, so tapping Sleep explained Charge. Sleep, Recovery, Strain: three taps, three
    // destinations, each about the number that was pressed.

    private var heroCard: some View {
        TodayTrioHeroView(
            scores: heroScores,
            carriedFrom: heroIsCarried ? heroDateLabel : nil,
            chargeNote: heroCharge == nil ? chargeGap?.text : nil,
            onTapScore: { index in
                switch index {
                case 0: openRoute(.sleep)
                case 1: openRoute(.charge(chargeHeroFigure))
                default: openRoute(.metric(HeroRingMetric.effort))
                }
            }
        )
        // The glass panel, LIFTED (owner, 2026-12: shadows behind the special tiles). The shadow sits on the
        // background shape alone, so the rings and text above it are not composited into it.
        .background(NoopPanelSurface(cornerRadius: TelosRadius.hero, elevated: true, surfaceOpacity: cardOpacity))
    }

    /// The Charge ring's figure as drawn, handed to `ChargeDetailView` so the two never disagree. Origin
    /// follows `heroCharge`'s own order; the last fallback there is the carried cloud row.
    private var chargeHeroFigure: ChargeHeroFigure {
        let ring = heroScores.first(where: { $0.id == 1 })
        let fromCarriedCloud = whoopChargeToday == nil && noopCharge == nil && displayDay?.recovery == nil
            && heroCharge != nil
        let origin: ChargeFigureOrigin
        if whoopChargeToday != nil || fromCarriedCloud { origin = .whoop }
        else if noopCharge != nil { origin = .own }
        else if heroCharge != nil { origin = .stored }
        else { origin = .absent }
        return ChargeHeroFigure(value: heroCharge, sourceLabel: ring?.secondary,
                                confidence: ring?.confidence ?? .solid, origin: origin,
                                isCarried: ring?.isCarried ?? heroIsCarried,
                                carriedFrom: heroIsCarried ? heroDateLabel : nil,
                                dayKey: fromCarriedCloud ? (cloudDay?.day ?? selectedDayKey) : selectedDayKey,
                                // Rest is read for the selected day, so it does not belong to a carried one.
                                restPercent: fromCarriedCloud ? nil : (noopRest ?? restScore))
    }

    /// The three rings, in the order the wearer asked for: Sleep, Recovery, Strain.
    /// NOOP's OWN THREE SCORES, each on 0–100, preferred over everything else.
    ///
    /// The rings showed WHOOP's recovery, strain and sleep performance for a while. They are back to the
    /// app's own Charge, Effort and Rest, because those are the figures the rest of the app — the level,
    /// the quests, the coach — is built on, and a hero that disagreed with every screen below it was the
    /// one number on Today that could not be explained from inside the app. Order: the computed lane,
    /// then the merged day, and WHOOP's figure only when the app has nothing of its own for the day.
    ///
    /// EXCEPT FOR THE NIGHT. Rest and Charge are made from the night, and WHOOP can hold the strap for
    /// itself overnight — then this app records nothing, and its own Rest and Charge are computed from
    /// scraps and read badly wrong. So where WHOOP has scored THIS day's sleep or recovery (its own row,
    /// not one carried from yesterday), its figure wins; the app's own is used where WHOOP has none.
    /// Effort is the app's own either way: the day's load is measured all day, not overnight.
    private var whoopChargeToday: Double? { cloudIsCarried ? nil : cloudDay?.recovery }
    private var whoopRestToday: Double? { cloudIsCarried ? nil : cloudSleepScore }
    private var heroCharge: Double? { whoopChargeToday ?? noopCharge ?? displayDay?.recovery ?? cloudDay?.recovery }
    /// ON ONE AXIS WITH THE TARGET MARK. When the ring shows WHOOP's own strain, the fill is placed through
    /// the INVERSE calibration (`StrainCalibration.effort100(strain21:)`) — the same mapping the optimal-
    /// strain ceiling's mark uses — so the arc crosses the mark exactly when WHOOP's strain reaches the
    /// band top. The linear ×100/21 the fill used before put the two on different axes whenever a
    /// calibration exists (both reduce to ×100/21 without one).
    private var heroEffort: Double? {
        heroOwnEffort ?? cloudDay?.strain.map { StrainCalibration.effort100(strain21: $0) }
    }
    /// The app's OWN Effort for the hero (0–100), nil when the ring is falling back to WHOOP's figure.
    /// Kept apart so the O8 calibration is applied only to a number the app measured — WHOOP's strain is
    /// already on WHOOP's axis and must not be put through a curve fitted to map ours onto it.
    private var heroOwnEffort: Double? {
        // ONE RESOLVER for the ring, the Key Metrics tile, the Effort detail and the widget
        // (`StrainScorer.resolvedOwnEffort`; the detail and widget read it via `Repository.todayEffortNow`).
        // A ZERO THE STRAP DID NOT EARN yields to WHOOP's strain for THIS day (its own row, not a carried one).
        StrainScorer.resolvedOwnEffort(live: selectedDayOffset == 0 ? liveTodayStrain : nil,
                                       computed: noopEffort, merged: displayDay?.strain,
                                       cloudStrain21: cloudIsCarried ? nil : cloudDay?.strain)
    }
    /// Today's Effort on WHOOP's 0–21 axis, for comparing with WHOOP's optimal-strain band: the app's own
    /// Effort through the calibration (linear ×21/100 without one), or WHOOP's own strain when the ring is
    /// showing that.
    private var heroEffortStrain21: Double? {
        if let own = heroOwnEffort { return StrainCalibration.strain21(effort100: own) }
        return cloudDay?.strain
    }
    /// The Effort ring's number. On the WHOOP scale a ring that is showing WHOOP's own strain shows it as
    /// WHOOP gave it, rather than round-tripping it through ×100/21 and the calibration curve.
    private var heroEffortText: String {
        if heroOwnEffort == nil, effortScale == .whoop, let cloud = cloudDay?.strain {
            return String(format: "%.1f", cloud)
        }
        return heroEffort.map { UnitFormatter.effortDisplay($0, scale: effortScale) } ?? TelosType.absent
    }
    /// The Key Metrics Effort tile: the ring's figure, except a CARRIED earlier cloud day (the tile has no
    /// footer to say it is carried, so it shows no value rather than yesterday's as today's).
    private var tileEffort: Double? { cloudIsCarried && heroOwnEffort == nil ? nil : heroEffort }
    private var heroRest: Double? { whoopRestToday ?? noopRest ?? restScore ?? cloudSleepScore }

    /// Everything the lock-screen strip shows from this screen, as one key for the task that hands it over.
    private var stripFiguresKey: String {
        "\(selectedDayOffset)|\(selectedDayKey)|\(Int(stepCount ?? -1))|\(heroEffortText)|\(Int(heroEffort ?? -1))|\(Int(optimalStrainCeiling.map { $0 * 10 } ?? -1))"
    }

    /// Whether the rings are showing the carried cloud row — i.e. the app has nothing of its own.
    private var heroIsCarried: Bool {
        cloudIsCarried && noopCharge == nil && noopEffort == nil && noopRest == nil
            && displayDay?.recovery == nil && restScore == nil
    }

    private var heroScores: [HeroScore] {
        // Confidence applies to the app's OWN figure; WHOOP's own score carries no tier here. While the
        // baseline is still forming and there is no Charge at all, the ring says so ("n of m").
        let chargeIsOwn = whoopChargeToday == nil && noopCharge != nil
        let restIsOwn = whoopRestToday == nil && noopRest != nil
        var chargeConf: TelosConfidence = chargeIsOwn ? chargeConfidence : .solid
        if heroCharge == nil, case .calibrating(let nights) = chargeDisplay {
            chargeConf = .calibrating(done: nights, total: Baselines.minNightsSeed)
        }
        let restConf: TelosConfidence = restIsOwn ? restConfidence : .solid
        // Effort's tier only qualifies the app's own figure, never WHOOP's strain.
        let effortConf: TelosConfidence = heroOwnEffort != nil ? effortConfidence : .solid
        // EFFORT ON THE APP'S 0–100 AXIS (so the target caret shares it), printed on the wearer's scale; a
        // ring showing WHOOP's own strain prints it as WHOOP gave it.
        let scale = effortScale
        let cloudRaw: Double? = (heroOwnEffort == nil && scale == .whoop) ? cloudDay?.strain : nil
        let effortFormat: (Double) -> String = { value in
            cloudRaw.map { String(format: "%.1f", $0) } ?? UnitFormatter.effortDisplay(value, scale: scale)
        }
        let target = effortTarget100
        return [
            HeroScore(id: 0, label: "Rest", value: heroRest, unit: "%", tint: TelosColor.rest,
                      glyph: "moon.stars.fill",
                      secondary: displayDay?.totalSleepMin.map { _ in String(localized: "Asleep \(sleepText)") },
                      confidence: restConf, isCarried: heroIsCarried,
                      accessibilityText: Self.ringAccessibility(String(localized: "Rest"),
                                                                heroRest.map { heroPercent($0) }, restConf)),
            HeroScore(id: 1, label: "Charge", value: heroCharge, unit: "%", tint: TelosColor.charge,
                      glyph: "bolt.fill",
                      confidence: chargeConf, isCarried: heroIsCarried,
                      accessibilityText: Self.ringAccessibility(String(localized: "Charge"),
                                                                heroCharge.map { heroPercent($0) }, chargeConf)),
            // The day's target is the top of the band this morning's Charge suggests — a population
            // band, so it is named "typical range" (HEALTH_V2 H2), never the wearer's own ceiling.
            HeroScore(id: 2, label: "Effort", value: heroEffort, format: effortFormat, tint: TelosColor.effort,
                      target: target, glyph: "waveform.path.ecg",
                      secondary: target.map {
                          String(localized: "Typical range ≤ \(UnitFormatter.effortDisplay($0, scale: scale))")
                      },
                      confidence: effortConf,
                      isCarried: heroIsCarried && heroOwnEffort == nil,
                      accessibilityText: Self.ringAccessibility(String(localized: "Effort"),
                                                                heroEffort.map { _ in heroEffortText }, effortConf)),
        ]
    }

    /// One ring's VoiceOver sentence: name, value (or "no data") and — when not solid — the confidence.
    static func ringAccessibility(_ name: String, _ value: String?, _ confidence: TelosConfidence) -> String {
        var parts = [name, value ?? String(localized: "no data")]
        switch confidence {
        case .solid: break
        case .building: parts.append(String(localized: "building confidence"))
        case .calibrating: parts.append(String(localized: "calibrating"))
        }
        return parts.joined(separator: ", ")
    }

    /// A persisted `ScoreConfidence` tier as the design system's confidence. Unknown → solid (no badge):
    /// an unreadable tier is never shown as a provisional one either.
    static func telosConfidence(_ tier: ScoreConfidence?) -> TelosConfidence {
        switch tier {
        case .calibrating?: return .calibrating(done: nil, total: nil)
        case .building?: return .building
        default: return .solid
        }
    }

    /// THE SHARED ROUTE TABLE, not a local copy of half of it.
    ///
    /// This switch used to handle `.sleep` and `.metric` and send everything else to `EmptyView()`, so
    /// the water tile and the energy tile pushed a BLANK SCREEN — the tap worked, the navigation
    /// happened, and what arrived was nothing, which is indistinguishable from a control that does not
    /// respond. Every route now resolves through the same `tabRouteScreen` the rest of the app pushes
    /// through, so a route added there can never silently dead-end here.
    @ViewBuilder
    private var heroTapDestination: some View {
        if let heroTap {
            tabRouteScreen(heroTap)
        }
    }

    /// Strain on WHOOP's scale. The cloud row already is; a local Effort is 0–100 and is mapped through the
    /// wearer's O8 calibration (`StrainCalibration`), which is the old `/ 100 × 21` until ≥ 10 paired days
    /// exist.
    private var heroStrain21: Double? {
        if let cloud = cloudDay?.strain { return cloud }
        guard let local = effortStrain(displayDay) else { return nil }
        return min(StrainCalibration.strain21(effort100: local), whoopStrainMax)
    }

    /// The top of the day's recommended strain band, on WHOOP's scale. Through the ONE target resolution
    /// (`TodayEffortTarget`) the live-workout card and the lock-screen strip also read, so the band lookup
    /// and its placement on the 0–100 axis live in a single place. Same inputs, same result as before.
    ///
    /// TODAY'S CHARGE, THE ONE ON THE RING (owner, 2026-12). This read `cloudDay?.recovery` first, which is
    /// a WHOOP row CARRIED from an earlier day when today has none yet, and skipped the app's own Charge:
    /// a red Charge on the ring could sit beside yesterday's green ceiling.
    private var optimalStrainCeiling: Double? {
        TodayEffortTarget.resolve(recovery: whoopChargeToday ?? noopCharge ?? displayDay?.recovery)
            .map { Double($0.upper21) }
    }

    /// The day the CARRIED figures are from. Only ever shown when they are carried — see `carriedFrom`
    /// on the hero.
    private var heroDateLabel: String {
        let key = (cloudIsCarried ? cloudDay?.day : nil) ?? selectedDayKey
        guard let date = WhoopCloudApi.localDayDate(key) else { return key }
        return Self.heroDateFormatter.string(from: date)
    }
    /// Built once: a `DateFormatter` is expensive to create, and this label is read in `body`.
    private static let heroDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM"
        return f
    }()

    // MARK: - Heart rate

    private var heartRateSection: some View {
        VStack(spacing: 8) {
            sectionHead("HEART RATE", trailing: "Live")
            // #979: the whole-day HR trend (Deep Timeline) still exists but was buried behind Metrics →
            // Show all → Deep Timeline. The whole live HR card remains a one-tap route into it.
            NavigationLink(value: TabRoute.fullDayChart) {
                card {
                    // Isolated leaf: it observes LiveState so the ~1 Hz HR notifies re-render ONLY
                    // this card, never the whole Today. Shows the current bpm live with a rolling
                    // beat-by-beat trace; falls back to today's banked 5-minute trace when idle.
                    LiquidLiveHR(tint: liquidHeart, fallback: hrValues, fallbackSegments: hrSegments,
                                 animated: dataLoaded)
                }
            }
            .buttonStyle(LiquidPressStyle())
            .accessibilityHint("Opens the full-day heart rate timeline")
        }
    }

    // MARK: - Your cards

    private var yourCardsSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text("YOUR CARDS").font(StrandFont.overline).tracking(1.6)
                    .foregroundStyle(StrandPalette.textTertiary)
                Spacer()
                Button { customizationDestination = .yourCards } label: {
                    // #492 item 4 parity: unify the Your Cards / Key Metrics edit affordance to "EDIT" across
                    // platforms (Android #563). Reuse the localized "Edit" key, uppercased at display, so this
                    // stays translated (BEARBEITEN / MODIFIER / …) without a new literal.
                    Text(String(localized: "Edit").uppercased()).font(StrandFont.overlineScaled(11)).tracking(1.0)
                        .foregroundStyle(StrandPalette.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 2)
            .padding(.top, 4)

            // Data-driven off the SAME @AppStorage the CUSTOMISE editor writes, so add / remove /
            // reorder in Customise reflects on the home screen live. The hydration filter mirrors classic
            // TodayView's `enabledDashboardCards` and Android's `it != HYDRATION || hydrationEnabled`.
            ForEach(DashboardCardPrefs.decodeEnabled(dashboardCardsRaw)
                        .filter { hydrationEnabled || $0 != .hydration }) { card in
                liquidCard(for: card)
            }
        }
    }

    // MARK: - Added cards (#today-hosted-cards)

    /// The Trends/Sleep cards the user hosted in Today, in their arranged order. Data-driven off the SAME
    /// @AppStorage the Customise editor writes, so add / remove / reorder reflects live. Each hosted card
    /// is the SAME view its home tab renders (a mirror, not a copy) and carries its own header, so this
    /// section adds no header of its own. Renders nothing until the user hosts a card.
    @ViewBuilder
    private var hostedCardsSection: some View {
        let cards = HostedCardPrefs.decodeEnabled(hostedCardsRaw)
        if !cards.isEmpty {
            VStack(spacing: NoopMetrics.sectionGap) {
                ForEach(cards) { card in
                    if let route = card.route {
                        // The link owns the tap: its destination opens the chart's own detail.
                        NavigationLink(value: route) { hostedCard(for: card).environment(\.chartDetailEnabled, false) }
                            .buttonStyle(.plain)
                    } else {
                        hostedCard(for: card)
                    }
                }
            }
        }
    }

    /// Dispatch a hosted card id to its native view. Each case renders the exact view the originating tab
    /// uses, so the Today copy and the home-tab copy never diverge. P0 hosts only Sleep marks.
    @ViewBuilder
    private func hostedCard(for card: HostedCard) -> some View {
        switch card {
        case .sleepMarks: SleepMarkCard()
        case .trendHRV, .trendRestingHR, .trendEffort:
            // The Trends charts, drawn by the tab's own ChartCard + TrendChart from the SAME resolved
            // points. `HostedTrendData` walks the `days` already in hand, so unlike the sleep model and
            // the stress curve there is no read behind these and nothing to gate.
            HostedTrendCard(card: card, days: repo.days, effortScale: effortScale)
        case .stressToday:
            // READ-ONLY, like `stages`: the Stress tab keeps the interactive timeline and this mirrors
            // only the display. `DaytimeLoadLine` is the tab's OWN line, so the host cannot drift into
            // a second drawing of the same day.
            NoopCard(tint: StressRamp.calm) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Stress through the day").strandOverline()
                    if hostedStressHours.contains(where: { $0.level != nil }) {
                        DaytimeLoadLine(hours: hostedStressHours)
                    } else {
                        // The honest blank: only waking hours score and an hour needs enough heart
                        // rate, so early morning is empty by construction rather than by failure.
                        Text("Calibrating")
                            .font(StrandFont.subhead)
                            .foregroundStyle(StrandPalette.textTertiary)
                            .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                    }
                }
            }
        case .asleepDuration: AsleepDurationCard(data: hostedAsleepDuration ?? AsleepDurationData.build(days: repo.days))
        case .stagesVsTypical:
            // Renders from the shared SleepModel built in load() (same inputs as the Sleep tab). Until that
            // async build lands — or on a device with no usable latest night — show the graceful placeholder
            // rather than a half-built card, mirroring how AsleepDuration degrades on no data.
            if let m = hostedSleepModel {
                StagesVsTypicalCard(model: m)
            } else {
                hostedSleepPlaceholder
            }
        case .nightDetail:
            // Renders from the same shared SleepModel built in load(). Until that async build lands — or on a
            // device with no usable latest night — show the graceful placeholder, mirroring stagesVsTypical.
            if let m = hostedSleepModel {
                NightDetailCard(model: m)
            } else {
                hostedNightDetailPlaceholder
            }
        case .sleepDebt:
            // Renders from the same shared SleepModel built in load(). Until that async build lands — or on a
            // device with no usable latest night — show the graceful placeholder, mirroring stagesVsTypical.
            if let m = hostedSleepModel {
                SleepDebtLedgerCard(model: m)
            } else {
                hostedSleepDebtPlaceholder
            }
        case .stages:
            // The READ-ONLY latest-night stage card — same shared SleepModel (same night + intervals as the
            // Sleep tab), rendered without the Sleep tab's nav/edit/nap interaction. Until the async build
            // lands — or on a device with no usable latest night — show the placeholder, as above.
            if let m = hostedSleepModel {
                StagesCard(model: m)
            } else {
                hostedSleepPlaceholder
            }
        case .hoursVsNeeded:
            // The single hours-vs-need % metric, rendered from the same shared SleepModel built in load().
            // Until that async build lands — or on a device with no usable latest night — show the graceful
            // placeholder, mirroring stagesVsTypical.
            if let m = hostedSleepModel {
                HoursVsNeededCard(model: m)
            } else {
                hostedHoursVsNeededPlaceholder
            }
        case .consistency:
            // The single sleep-consistency % metric, rendered from the same shared SleepModel built in
            // load(). Until that async build lands — or on a device with no usable latest night — show the
            // graceful placeholder, mirroring stagesVsTypical.
            if let m = hostedSleepModel {
                ConsistencyCard(model: m)
            } else {
                hostedConsistencyPlaceholder
            }
        }
    }

    /// Graceful empty state for a SleepModel-backed hosted card whose model hasn't built yet (first frame)
    /// or is nil (no usable latest night). Keeps the hosted slot present + labelled so add/remove/reorder in
    /// Customise still reads, without rendering a partial card. #today-hosted-cards.
    private var hostedSleepPlaceholder: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            SectionHeader("Stages vs typical", overline: "Last night")
            Text("Not enough nights yet.")
                .font(StrandFont.subhead)
                .foregroundStyle(StrandPalette.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                .background(NoopPanelSurface(tint: StrandPalette.restColor, cornerRadius: 12))
        }
    }

    /// Graceful empty state for the hosted "Night detail" grid before its shared SleepModel builds (first
    /// frame) or when there is no usable latest night. Same treatment as `hostedSleepPlaceholder`, labelled
    /// for this card so add/remove/reorder in Customise still reads. #today-hosted-cards.
    private var hostedNightDetailPlaceholder: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            SectionHeader("Night detail", overline: "Metrics")
            Text("Not enough nights yet.")
                .font(StrandFont.subhead)
                .foregroundStyle(StrandPalette.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                .background(NoopPanelSurface(tint: StrandPalette.restColor, cornerRadius: 12))
        }
    }

    /// Graceful empty state for the hosted "Sleep-debt ledger" before its shared SleepModel builds (first
    /// frame) or when there is no usable latest night. Same treatment as `hostedSleepPlaceholder`, labelled
    /// for this card so add/remove/reorder in Customise still reads. #today-hosted-cards.
    private var hostedSleepDebtPlaceholder: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            SectionHeader("Sleep-debt ledger", overline: "Last 14 nights")
            Text("Not enough nights yet.")
                .font(StrandFont.subhead)
                .foregroundStyle(StrandPalette.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                .background(NoopPanelSurface(tint: StrandPalette.restColor, cornerRadius: 12))
        }
    }

    /// Graceful empty state for the hosted "Hours vs Needed" card before its shared SleepModel builds (first
    /// frame) or when there is no usable latest night. Same treatment as `hostedSleepPlaceholder`, labelled
    /// for this card so add/remove/reorder in Customise still reads. #today-hosted-cards.
    private var hostedHoursVsNeededPlaceholder: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            SectionHeader("Hours vs Needed", overline: "Sleep")
            Text("Not enough nights yet.")
                .font(StrandFont.subhead)
                .foregroundStyle(StrandPalette.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                .background(NoopPanelSurface(tint: StrandPalette.restColor, cornerRadius: 12))
        }
    }

    /// Graceful empty state for the hosted "Consistency" card before its shared SleepModel builds (first
    /// frame) or when there is no usable latest night. Same treatment as `hostedSleepPlaceholder`, labelled
    /// for this card so add/remove/reorder in Customise still reads. #today-hosted-cards.
    private var hostedConsistencyPlaceholder: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            SectionHeader("Consistency", overline: "Sleep")
            Text("Not enough nights yet.")
                .font(StrandFont.subhead)
                .foregroundStyle(StrandPalette.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                .background(NoopPanelSurface(tint: StrandPalette.restColor, cornerRadius: 12))
        }
    }

    /// One "Your cards" row for a given card type — honours the user's CUSTOMISE selection + order.
    /// Wired cards show real values; the rest render "–" for now (they still appear, so add/remove/
    /// reorder is reflected). stress → Stress screen, sleep → Sleep, everything else → Health.
    @ViewBuilder
    private func liquidCard(for card: DashboardCard) -> some View {
        switch card {
        case .stress:
            cardLink(.stress, title: card.title, sub: card.subtitle,
                     value: stressText, tint: StrandPalette.accent, frac: fracOver(stress, 3))
        case .fitnessAge:
            cardLink(.metric("fitness_age"), title: card.title, sub: card.subtitle,
                     // Bound symbol as on the Health hero (#2173), so a floored reading does not read
                     // exact here and bounded there.
                     value: fitnessAge.map { "\(fitnessAgeBoundSymbol($0))" + unitText($0, card.unit) }
                         ?? unitText(fitnessAge, card.unit),
                     tint: StrandPalette.chargeColor, frac: 0.5)
        case .vo2max:
            // H15: an integer with its ±5 band — the estimate's own error, never a false decimal.
            cardLink(.metric("vo2max_est"), title: card.title, sub: card.subtitle,
                     value: vo2max.map { "\(Int($0.rounded())) ±5" + (card.unit.isEmpty ? "" : " " + card.unit) }
                         ?? Self.noValueDash,
                     tint: StrandPalette.chargeColor, frac: 0.5)
        case .vitality:
            cardLink(.metric("vitality"), title: card.title, sub: card.subtitle,
                     value: intText(vitality), tint: liquidPurple, frac: frac(vitality))
        case .hrv:
            cardLink(.metric("hrv"), title: card.title, sub: card.subtitle,
                     value: unitText(displayDay?.avgHrv, card.unit), tint: StrandPalette.metricCyan,
                     frac: fracOver(displayDay?.avgHrv, 120))
        case .restingHr:
            cardLink(.metric("rhr"), title: card.title, sub: card.subtitle,
                     value: unitText(displayDay?.restingHr.map(Double.init), card.unit),
                     tint: StrandPalette.metricRose, frac: fracOver(displayDay?.restingHr.map(Double.init), 100))
        case .respiratory:
            cardLink(.metric("resp_rate"), title: card.title, sub: card.subtitle,
                     value: unitText(displayDay?.respRateBpm, card.unit, decimals: 1),
                     tint: StrandPalette.accent, frac: fracOver(displayDay?.respRateBpm, 24))
        case .steps:
            // Route by the EXACT (key, source) the tile chose to display — measured my-whoop, imported
            // apple-health, or the my-whoop estimate — NOT by bare key (bare "steps" resolves to
            // apple-health and would mismatch a WHOOP-measured value). Order-independent.
            cardLink(.metricSourced(key: stepsDetailKey, source: stepsDetailSource), title: card.title, sub: card.subtitle,
                     value: stepsText, tint: StrandPalette.metricCyan, frac: fracOver(stepCount, 10000))
        case .bloodOxygen:
            // #1627: these two were the last cards still on the "not wired yet" placeholder, so on iOS 26 —
            // where Liquid Today is the DEFAULT Today screen — Blood Oxygen and Skin Temp read "–" for
            // everyone while every other card on the same screen showed a real number off the same
            // `displayDay`. Reported with a clean A/B: turning Liquid Today off restored both immediately.
            //
            // The VALUE resolution is copied from the Key Metrics tile below rather than reinvented —
            // candidate fallback and experimental gating included — so the card and the tile cannot
            // disagree about the same day's number. The tile's key/route handling is deliberately NOT
            // copied; see below for why the two are not interchangeable.
            let spo2Real = displayDay?.spo2Pct ?? vitalsDay?.spo2Pct
            let spo2CandidateOn = PuffinExperiment.spo2CandidateDisplayEnabled
            let spo2Candidate = spo2Real == nil && spo2CandidateOn
                ? spo2CandidateByDay[cachedDisplayDay?.day ?? selectedDayKey]
                : nil
            let spo2 = spo2Real ?? spo2Candidate
            // ALWAYS routes to "spo2", never "spo2_candidate". The Key Metrics tile switches that string,
            // but there it is a SPARKLINE SERIES key (ktile feeds it to windowedSpark; navigation goes
            // through its separate detailMetric argument). Here the string is a NAVIGATION route resolved
            // against MetricCatalog — which has no "spo2_candidate" entry — so switching it would drop the
            // tap into the Health catch-all instead of the Blood Oxygen detail. Same literal, two different
            // key spaces.
            // The candidate MUST carry its label. Every other surface that shows it says "strap estimate
            // (unverified)" — the Key Metrics tile below, VitalSignsSummary, the classic TodayView — and
            // PuffinExperiment's own doc says the toggle surfaces it "in the Blood Oxygen tile/card,
            // labelled". An unlabelled number here would read as a measured SpO2 on the one surface that
            // is the DEFAULT Today screen on iOS 26. The subtitle is the slot this card has.
            cardLink(.metric("spo2"),
                     title: card.title,
                     sub: spo2Candidate != nil ? String(localized: "strap estimate (unverified)") : card.subtitle,
                     // Em dash, not the en dash the stub used: the classic Blood Oxygen card and
                     // skinTempCardValue both return "—", so the stub's "–" would have left the two
                     // adjacent cards printing different glyphs for the same "no reading" state.
                     value: spo2.map { String(format: "%.0f%%", locale: AppLanguage.activeLocale, $0) } ?? "—",
                     tint: StrandPalette.metricCyan, frac: fracOver(spo2, 100))
        case .skinTemp:
            // Skin temp has NO Key Metrics tile to mirror (KeyMetric has no skinTemp case), so this uses
            // the classic card's extracted resolver instead — the same one TodayView calls, which is why
            // it is a static: the formatting decision is testable without a live view.
            //
            // frac stays nil deliberately. A signed deviation has no natural 0–100 fill, and a ring drawn
            // from one would imply a magnitude the number does not carry.
            // #1844: lead with the night's measured ABSOLUTE when it has one; deviation nights unchanged.
            let skin = skinTempLeadReading
            cardLink(.metric("skin_temp"), title: card.title, sub: card.subtitle,
                     value: TodayView.skinTempCardValue(reading: skin, fahrenheit: temperatureUnit == .fahrenheit),
                     tint: StrandPalette.metricAmber, frac: nil)
        case .calories:
            // #616: show the resolved imported-first value and route to the matching detail source, like
            // the Steps card — was a "–" placeholder wired to the imported-only detail.
            cardLink(.metricSourced(key: caloriesDetailKey, source: caloriesDetailSource), title: card.title, sub: card.subtitle,
                     value: intText(caloriesCount), tint: StrandPalette.metricAmber, frac: fracOver(caloriesCount, 800))
        case .sleep:
            cardLink(.sleep, title: card.title, sub: card.subtitle,
                     value: sleepText, tint: StrandPalette.restColor, frac: fracOver(displayDay?.totalSleepMin, 480))
        case .hydration:
            // #989: was hardcoded "–". `HydrationGoal.cardValueString` is unit-tested and byte-identical to
            // the Android twin, but classic TodayView was its only caller — so on the DEFAULT screen a
            // logged drink never appeared. Same "<total> / <goal> L" string and the same goal fraction on
            // the ring as classic; "—" only when the goal is genuinely underivable.
            cardLink(.hydration, title: card.title, sub: card.subtitle,
                     value: hydrationGoalML.map {
                         HydrationGoal.cardValueString(totalML: hydrationTotalML ?? 0, goalML: $0)
                     } ?? "—",
                     tint: StrandPalette.metricCyan,
                     frac: hydrationGoalML.map {
                         HydrationGoal.fraction(totalML: hydrationTotalML ?? 0, goalML: $0)
                     })
        case .coupled:
            // A tap-through to the full Coupled day screen. No value.
            cardLink(.coupled, title: card.title, sub: card.subtitle,
                     value: "", tint: StrandPalette.chargeColor, frac: 0.6)
        case .coach:
            // #1862: a sheet rather than a push — the point of the card is to try Coach WITHOUT
            // leaving Today.
            cardAction(title: card.title, sub: card.subtitle, value: "",
                       tint: StrandPalette.accent, frac: 0.5) { showCoachLauncher = true }
        }
    }

    /// One card row pushing its `TabRoute` by value — the first hop off the Today root must ride
    /// the tab's `NavigationPath` so a re-tap of the Today tab can pop it (#198; see TabRoute.swift).
    private func cardLink(_ route: TabRoute, title: String, sub: String,
                          value: String, tint: Color, frac: Double?) -> some View {
        NavigationLink(value: route) {
            cardLinkBody(title: title, sub: sub, value: value, tint: tint, frac: frac)
        }
        .buttonStyle(LiquidPressStyle())
    }

    /// The same row, running `action` instead of pushing (#1862). Coach is the one dashboard card that
    /// opens a SHEET, so it cannot ride `NavigationLink`; sharing `cardLinkBody` keeps the two kinds of
    /// row from drifting apart visually.
    private func cardAction(title: String, sub: String, value: String, tint: Color, frac: Double?,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            cardLinkBody(title: title, sub: sub, value: value, tint: tint, frac: frac)
        }
        .buttonStyle(LiquidPressStyle())
    }

    @ViewBuilder
    private func cardLinkBody(title: String, sub: String, value: String,
                              tint: Color, frac: Double?) -> some View {
        HStack(spacing: 12) {
                // V2: a 30 pt static TelosRing (shapes only, no gesture of its own, so the row keeps its
                // tap). A card with no figure (frac nil) draws the dashed bare track, never a zero arc.
                TelosRing(value: frac, scale: 1, color: tint, diameter: 30, showsValue: false,
                          animatesChanges: false)
                    .allowsHitTesting(false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title.uppercased()).font(StrandFont.overlineScaled(11)).tracking(1.0)
                        .foregroundStyle(StrandPalette.textPrimary)
                    Text(sub).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                }
                Spacer(minLength: 8)
                Text(value).font(StrandFont.number(17)).foregroundStyle(StrandPalette.textPrimary)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StrandPalette.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        .background(NoopPanelSurface(tint: tint, cornerRadius: 20, surfaceOpacity: cardOpacity))
    }

    // MARK: - Synthesis (greeting + readiness pills + one-liner)

    /// Liquid parity with classic `effortZeroNote`: the "no cardio load yet" line shown in the synthesis
    /// card when today's Effort is ~0, so a calm day explains itself instead of a bare 0. Reuses classic's
    /// String Catalog entry verbatim — one key serves both Today screens.
    private var effortZeroNote: String? {
        guard EffortDisplay.showsZeroNote(strain: effortStrain(displayDay), isToday: selectedDayOffset == 0) else { return nil }
        // O6: Edwards' zone 1 starts at 50% of max heart rate (it was 50% of the reserve before the fix).
        return String(localized: "No cardio load yet. Effort builds once your heart rate climbs into your effort zone (around 50% of your max heart rate). A calm day honestly reads near zero.")
    }

    private var synthesisSection: some View {
        VStack(spacing: 8) {
            HStack {
                Text(greeting).font(StrandFont.rounded(19)).foregroundStyle(StrandPalette.textPrimary)
                    .lineLimit(1).minimumScaleFactor(0.6)   // yield to the pills rather than push them to wrap
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    if let word = readinessWord {
                        Text(word)
                            .font(StrandFont.caption.weight(.bold))
                            .foregroundStyle(StrandPalette.chargeColor)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(StrandPalette.chargeColor.opacity(0.14))
                                .overlay(Capsule().strokeBorder(StrandPalette.chargeColor.opacity(0.3), lineWidth: 1)))
                    }
                    HStack(spacing: 5) {
                        Circle().fill(StrandPalette.chargeColor).frame(width: 6, height: 6)
                        Text(chargeDisplay.stateLabel)
                            .font(StrandFont.caption.weight(.bold))
                            .foregroundStyle(StrandPalette.chargeColor)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().strokeBorder(StrandPalette.chargeColor.opacity(0.3), lineWidth: 1))
                }
                .fixedSize(horizontal: true, vertical: false)   // pills keep their natural width — no "Calibrating" wrap
            }
            .padding(.horizontal, 2)
            .padding(.top, 4)

            // NOT ONE BIG BUTTON ANY MORE. The recommendations inside are tappable and the header carries a
            // refresh, and a Button inside a Button's label swallows the inner tap — so the expand toggle
            // is a tap on the text area plus the show/hide control, and the inner controls win their own
            // taps. The WORKOUTS TODAY section sits below, outside the toggle area (StateTileViews.swift).
            card {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            // STATE, not "Synthesis". The card used to summarise how the day reads;
                            // it now also names what the day is measurably SHORT of, and "synthesis"
                            // describes the method rather than the content.
                            Text("STATE").font(StrandFont.overline).tracking(1.6)
                                .foregroundStyle(StrandPalette.textSecondary)
                            Spacer()
                            Button { withAnimation(.easeInOut(duration: 0.2)) { synthesisExpanded.toggle() } } label: {
                                Text(synthesisExpanded
                                     ? String(localized: "hide")
                                     : String(localized: "show"))
                                    .font(StrandFont.caption)
                                    .foregroundStyle(StrandPalette.textTertiary)
                            }
                            .buttonStyle(.plain)
                            // Today only: a refresh of a past day's state would regenerate TODAY's mission.
                            if selectedDayOffset == 0 {
                                StateRefreshButton { await refreshState() }
                            }
                        }
                        // While the baseline calibrates, the honest "N of 4 nights" progress replaces the
                        // readiness one-liner here — the same swap classic makes (`calibrationDetail ??
                        // synthesisCardDetail`), so the count the short greeting pill can't carry lands in
                        // the card and both Today screens read identically.
                        Text(chargeDisplay.calibrationDetail ?? synthLine)
                            .font(StrandFont.body).foregroundStyle(StrandPalette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        // THE WEEK PLAN's word for today (HEALTH_V2 S3) — the day's slice of the "This
                        // week" card on Health. Today only; absent until the plan has evaluated today.
                        if selectedDayOffset == 0, let guidance = weekGuidanceLine {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "calendar")
                                    .font(StrandFont.footnote)
                                    .foregroundStyle(TelosColor.teal)
                                    .accessibilityHidden(true)
                                Text(guidance)
                                    .font(StrandFont.footnote)
                                    .foregroundStyle(StrandPalette.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        // WHAT THE DAY IS SHORT OF, worst first. Only things that are both measured and
                        // still fixable today — see `DayDeficits`. An empty list is an empty space, not
                        // a "nothing to report", because the absence of a deficit is not news.
                        if !deficits.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                // Each line is tappable: it routes to the matching in-app action (log water,
                                // breathe, sleep, start a walk / workout) or opens its reasoning + Ask coach.
                                ForEach(deficits.prefix(4)) { deficit in
                                    StateRecommendationRow(
                                        recommendation: StateActionMapper.recommendation(for: deficit),
                                        tint: deficitTint(deficit.severity),
                                        navigate: { openRoute($0) })
                                }
                            }
                            .padding(.top, 2)
                        }
                        // The reason the count is not moving, when nights are arriving empty. Sits under
                        // the progress rather than replacing it: the wearer needs both the number and why.
                        if let why = summaryCalibrationReason {
                            Text(why).font(StrandFont.caption)
                                .foregroundStyle(StrandPalette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        // #530 follow-up: the classic hero's "no cardio load yet" note (effortZeroNote),
                        // shown on a calm day so today's ~0 Effort explains itself instead of a bare 0.
                        if let note = effortZeroNote {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "info.circle")
                                    .font(StrandFont.footnote)
                                    .foregroundStyle(StrandPalette.effortColor)
                                    .accessibilityHidden(true)
                                Text(note)
                                    .font(StrandFont.footnote)
                                    .foregroundStyle(StrandPalette.textTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if synthesisExpanded {
                            Text(LocalizedStringKey(readiness.summary)).font(StrandFont.caption)
                                .foregroundStyle(StrandPalette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { synthesisExpanded.toggle() } }
                    // THE WORKOUT HALF: further sessions for today. Today only — suggestions for a day
                    // that is over are instructions nobody can follow.
                    if selectedDayOffset == 0 {
                        StateWorkoutsSection(figures: stateFigures) {
                            // The tile now rewrites the mission by itself when the day has moved on
                            // (a finished session, the Effort target reached, two and a half hours of
                            // staleness). Re-read it here so the strip above stops showing the morning's.
                            if let mission = DailyMissionStore.today()?.text { dailyMission = mission }
                        }
                    }
                }
            }
            .modifier(StateTilePresentationHost(navigate: { openRoute($0) }))
        }
    }

    /// Today's figures for the STATE tile's workout suggestions, on the same axes the hero shows them.
    private var stateFigures: StateTrainingFigures {
        StateTrainingFigures(
            charge: heroCharge,
            effortNow: heroEffort,
            effortTarget: optimalStrainCeiling.map { StrainCalibration.effort100(strain21: $0) },
            sleepDebtMin: sleepDebtMinutes,
            stress: stress)
    }

    /// The STATE tile's refresh: recompute the deficits and the energy bank from the latest figures, then
    /// have the coach rewrite the mission and the workout suggestions (cache bypassed, throttled).
    private func refreshState() async {
        let missionUpdated = await StateCoachController.shared.refresh(repo: repo, profile: profile, coach: coach) {
            await loadStateAndEnergy(stressByDay: await repo.bankedStressMinutes())
            CoachDaySnapshot.energy = energy
            return stateFigures
        }
        if missionUpdated, let mission = DailyMissionStore.today()?.text { dailyMission = mission }
    }

    // MARK: - Recovery vitals

    private var recoveryVitalsSection: some View {
        // PER-FIELD, today-first carry: each vital reads today's own value, else falls back to the prior
        // day that recorded THAT vital (#1842 — `vitalsDay` is the freshest row with ANY of the three, so it
        // blanks one the row lacks). Coalesce ONCE so the number and its fill fraction agree.
        let hrv = displayDay?.avgHrv ?? hrvDay?.avgHrv
        let rhr = (displayDay?.restingHr ?? restingHrDay?.restingHr).map(Double.init)
        let resp = displayDay?.respRateBpm ?? vitalsDay?.respRateBpm
        return card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("RECOVERY VITALS").font(StrandFont.overline).tracking(1.6)
                        .foregroundStyle(StrandPalette.textSecondary)
                    Spacer()
                    if let line = vitalsProvenanceLine {
                        Text(line).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                    }
                }
                // #706/#684: the same trends the HRV / Resting HR / Respiratory dashboard cards push. These
                // rows show the SAME three vitals and had no way through, so this card was the one place on
                // Today where a metric was a dead end. Routes taken from `liquidCard`'s own cases so the two
                // surfaces cannot send the same vital to different trends.
                vitalRow(String(localized: "Heart-rate variability"), unitText(hrv, "ms"),
                         StrandPalette.metricCyan, fracOver(hrv, 120), route: .metric("hrv"))
                vitalRow(String(localized: "Resting heart rate"), unitText(rhr, "bpm"),
                         StrandPalette.metricRose, fracOver(rhr, 100), route: .metric("rhr"))
                vitalRow(String(localized: "Breaths per minute"), unitText(resp, "rpm", decimals: 1),
                         StrandPalette.accent, fracOver(resp, 24), route: .metric("resp_rate"))
            }
        }
    }

    /// A recovery-vital row, optionally pushing its own metric trend.
    ///
    /// `route: nil` renders exactly what shipped before - no link, no chevron - so a row that goes nowhere
    /// never claims otherwise. `LiquidPressStyle` is not decoration: a bare `NavigationLink` applies the
    /// default link chrome and would tint the whole row, which is the same reason `cardLink` carries it.
    private func vitalRow(_ label: String, _ value: String, _ tint: Color, _ frac: Double?,
                          route: TabRoute? = nil) -> some View {
        Group {
            if let route {
                NavigationLink(value: route) { vitalRowBody(label, value, tint, frac, linked: true) }
                    .buttonStyle(LiquidPressStyle())
            } else {
                vitalRowBody(label, value, tint, frac, linked: false)
            }
        }
    }

    private func vitalRowBody(_ label: String, _ value: String, _ tint: Color, _ frac: Double?,
                              linked: Bool) -> some View {
        HStack(spacing: 12) {
            // V2 (§6.2): a 28 pt static TelosRing in place of the small vessel. Shapes only, no gesture of
            // its own (so the row's NavigationLink keeps the tap), bare dashed track when absent.
            TelosRing(value: frac, scale: 1, color: tint, diameter: 28, showsValue: false, animatesChanges: false)
                .allowsHitTesting(false)
            Text(label).font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
            Spacer()
            Text(value).font(StrandFont.number(15)).foregroundStyle(StrandPalette.textPrimary)
            if linked {
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StrandPalette.textTertiary)
            }
        }
    }

    // MARK: - Key metrics grid

    /// The chosen detailed-graph window's oldest day key (1 week / 2 weeks / 1 month ending on the
    /// selected day). The loader banks a 30-day superset; render filters down so a window change in the
    /// editor applies instantly, no reload.
    private var sparkWindowCutoffKey: String {
        let days = (keyMetricsWindowDays == 7 || keyMetricsWindowDays == 30) ? keyMetricsWindowDays : 14
        let cal = Calendar.current
        let anchor = cal.startOfDay(for: selectedLogicalDay)
        return Repository.localDayKey(cal.date(byAdding: .day, value: -(days - 1), to: anchor) ?? anchor)
    }

    /// A metric's spark values inside the chosen window, oldest → newest.
    private func windowedSpark(_ key: String, cutoff: String) -> [Double] {
        (kSparks[key] ?? []).filter { $0.0 >= cutoff }.map { $0.1 }
    }

    /// `MetricCatalog.all` by key, first entry winning — exactly what `all.first(where:)` returned — so a
    /// tile's tap-through lookup is O(1) instead of a linear scan per tile per render.
    private static let metricCatalogByKey: [String: MetricDescriptor] =
        Dictionary(MetricCatalog.all.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })

    /// The Key-Metrics header's trailing label for the chosen detailed-graph window (Android twin).
    private var trendWindowLabel: String {
        switch keyMetricsWindowDays {
        case 7: return String(localized: "7-day trend")
        case 30: return String(localized: "30-day trend")
        default: return String(localized: "14-day trend")
        }
    }

    private var keyMetricsSection: some View {
        // HRV / Rest HR (+ Blood Oxygen / Respiratory) tiles share the recovery vitals' per-field
        // today-first carry so they don't blank at the rollover while Recovery/Strain/Rest stay strictly
        // today's own (they are scored surfaces).
        let hrv = displayDay?.avgHrv ?? hrvDay?.avgHrv
        let rhr = (displayDay?.restingHr ?? restingHrDay?.restingHr).map(Double.init)
        // The detailed-graph window's cutoff, resolved ONCE for the whole grid rather than per tile.
        let sparkCutoff = sparkWindowCutoffKey
        return VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                sectionHead("KEY METRICS", trailing: trendWindowLabel)
                // #430 parity: the SAME editor the classic grid uses — selection + order + Detailed tiles.
                Button { customizationDestination = .keyMetrics } label: {
                    Text(String(localized: "Edit").uppercased())
                        .font(StrandFont.overlineScaled(11))
                        .tracking(1.0)
                        .foregroundStyle(StrandPalette.accent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit Key Metrics")
            }
            // #430 parity: the grid honours the Key-Metrics editor (selection + order, all ten metrics)
            // instead of a hard-coded six — the bespoke Sleep-hours ktile gives way to the shared REST
            // score tile, aligning the liquid grid with the classic macOS grid and Android.
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: NoopMetrics.gap),
                    count: 2
                ),
                spacing: NoopMetrics.gap
            ) {
                ForEach(enabledKeyMetrics) { metric in
                    ktileFor(metric, hrv: hrv, rhr: rhr, sparkCutoff: sparkCutoff)
                }
            }
            NavigationLink(value: TabRoute.metricExplorer) {
                LiquidFullWidthNavigationAction("Show all metrics")
            }
            .buttonStyle(LiquidPressStyle())
        }
    }

    /// One editor-selected Key-Metric tile: the metric's value/tint/fill exactly as the old hard-coded
    /// tiles read them (Android's descriptor map is the twin), plus the metric-catalog `key` that names
    /// both its 14-day spark series and its tap-through detail. Weight reads the morning weigh-in merged
    /// with Apple Health (`latestWeight`), and so does the weight trend detail it opens.
    @ViewBuilder
    private func ktileFor(_ metric: KeyMetric, hrv: Double?, rhr: Double?, sparkCutoff: String) -> some View {
        switch metric {
        case .charge:
            // Reads the SAME resolved Charge the hero draws, not `displayDay?.recovery` raw — the tile and the
            // hero are the same number, so a carry that reached only one of them would put two answers for
            // Charge on one screen. (#543: one prior row feeds every recovery-derived read-out.) Strain below
            // stays raw, matching the Effort hero, which correctly does not carry.
            // The ring's own order first (WHOOP's night, then the app's own), so the two never disagree.
            let chargeTile: Double? = whoopChargeToday ?? noopCharge ?? chargeDisplay.pct
            ktile(String(localized: "Recovery"), icon: keyMetricIcon(metric), intText(chargeTile), "%", StrandPalette.chargeColor, frac(chargeTile), key: HeroRingMetric.charge, sparkCutoff: sparkCutoff)
        case .effort:
            // #492: Effort is a load index (0–100 NOOP / 0–21 WHOOP), NOT a percentage, and the unit was
            // wrong on either axis. Fixed on Android and in `TodayView` at the time; THIS view kept the old
            // form, so the tile also ignored the scale toggle — the hero ring above it read ~8 on the WHOOP
            // axis while this read 38. `effortText` is the same shared formatter the ring and the workout
            // rows use, so all three now agree by construction.
            // The ring's own resolution (`heroEffort`/`heroEffortText`), so tile, ring and the detail it opens agree.
            ktile(String(localized: "Strain"), icon: keyMetricIcon(metric), tileEffort == nil ? effortText(nil) : heroEffortText, "", StrandPalette.effortColor, frac(tileEffort), key: HeroRingMetric.effort, sparkCutoff: sparkCutoff)
        case .rest:
            // The Rest ring's order (WHOOP's night, then the app's own), without its carried cloud fallback.
            let restTile: Double? = whoopRestToday ?? noopRest ?? restScore
            ktile(String(localized: "Rest"), icon: keyMetricIcon(metric), intText(restTile), "%", StrandPalette.restColor, frac(restTile), key: HeroRingMetric.rest, sparkCutoff: sparkCutoff)
        case .hrv:
            ktile("HRV", icon: keyMetricIcon(metric), intText(hrv), "ms", StrandPalette.metricCyan, fracOver(hrv, 120), key: "hrv", sparkCutoff: sparkCutoff)
        case .restingHr:
            ktile(String(localized: "Rest HR"), icon: keyMetricIcon(metric), intText(rhr), "bpm", StrandPalette.metricRose, fracOver(rhr, 100), key: "rhr", sparkCutoff: sparkCutoff)
        case .bloodOxygen:
            // Queue 11a: the Liquid tile used to read `spo2Pct` only, with no candidate fallback at all
            // (unlike the classic `TodayView`/`VitalSignsSummary`), so an Oura-only or BLE-only WHOOP
            // 5/MG install with the experimental toggle ON still saw a bare "—" here. Falls back to the
            // device-conditional "spo2_candidate" mean (WHOOP: `spo2_candidate_82`; Oura: ceiling@100
            // `0x6F`, see `AnalyticsEngine.nightlySpo2CeilingMean`) only when `spo2Pct` is nil AND the
            // toggle is ON — same gating as the classic tile, never as the default.
            let spo2Real = displayDay?.spo2Pct ?? vitalsDay?.spo2Pct
            let spo2CandidateOn = PuffinExperiment.spo2CandidateDisplayEnabled
            let spo2CandidateValue = spo2Real == nil && spo2CandidateOn
                ? spo2CandidateByDay[cachedDisplayDay?.day ?? selectedDayKey]
                : nil
            let spo2 = spo2Real ?? spo2CandidateValue
            ktile(String(localized: "Blood Oxygen"), icon: keyMetricIcon(metric), intText(spo2), "%", StrandPalette.metricCyan, fracOver(spo2, 100), key: spo2CandidateValue != nil ? "spo2_candidate" : "spo2",
                  caption: spo2CandidateValue != nil ? String(localized: "strap estimate (unverified)") : nil, sparkCutoff: sparkCutoff)
        case .respiratory:
            let resp = displayDay?.respRateBpm ?? vitalsDay?.respRateBpm ?? respDay?.respRateBpm
            ktile(String(localized: "Respiratory"), icon: keyMetricIcon(metric), resp.map { String(format: "%.1f", locale: AppLanguage.activeLocale, $0) } ?? "—", "rpm", StrandPalette.accent, fracOver(resp, 24), key: "resp_rate", sparkCutoff: sparkCutoff)
        case .steps:
            ktile(String(localized: "Steps"), icon: keyMetricIcon(metric), stepsText, "", StrandPalette.chargeColor,
                  fracOver(stepCount, 10000), key: stepsDetailKey, detailMetric: stepsDetailMetric,
                  caption: stepsCaption, sparkCutoff: sparkCutoff)
        case .weight:
            // The newest weigh-in or Apple Health reading, one decimal in the wearer's unit; dated when
            // it is not the selected day's own.
            let weight = latestWeight
            ktile(String(localized: "Weight"), icon: keyMetricIcon(metric),
                  weight.map { WeightReading.number($0.kg, system: unitSystem) } ?? Self.noValueDash,
                  UnitFormatter.massUnit(unitSystem), StrandPalette.metricAmber, nil, key: "weight",
                  caption: weight.flatMap { $0.day == selectedDayKey ? nil : WeightReading.shortDate($0.day) },
                  sparkCutoff: sparkCutoff)
        case .calories:
            // #616: imported-first value (imported ?: activeKcalEst) + route the tap to the matching
            // detail source, so the number, its sparkline and the chart it opens all agree.
            ktile(String(localized: "Calories"), icon: keyMetricIcon(metric), intText(caloriesCount), "kcal", StrandPalette.metricAmber,
                  fracOver(caloriesCount, 800), key: "energy_kcal", detailMetric: caloriesDetailMetric, sparkCutoff: sparkCutoff)
        case .skinTemp:
            // Added 2026-08-24 (queue 11c follow-up): first Key Metrics appearance for Skin Temp — was
            // already a "Your Cards" tile (`DashboardCard.skinTemp`), never a Key Metrics one. Same
            // 2-level carry the Blood Oxygen case just above uses (displayDay → the cached vitals carry),
            // and the SAME `SkinTempDisplay` formatter every other skin-temp surface uses so a deviation
            // reads "+0.1 Δ°C" here exactly as it does on "Your Cards"/the Deep Timeline, never the plain
            // `%+.1f°` that read a fabricated absolute value for a signed deviation (#622).
            // #1844: same lead-with-the-absolute resolution as "Your Cards" above, so the two agree.
            let skinText = TodayView.skinTempCardValue(reading: skinTempLeadReading,
                                                       fahrenheit: temperatureUnit == .fahrenheit)
            // The card's own unit is deliberately empty — the value carries "°C"/"Δ°F" itself, same as
            // the classic TodayView Skin Temp card.
            ktile(String(localized: "Skin Temp"), icon: keyMetricIcon(metric), skinText, "", StrandPalette.metricAmber, nil, key: "skin_temp", sparkCutoff: sparkCutoff)
        }
    }

    private func keyMetricIcon(_ metric: KeyMetric) -> String {
        switch metric {
        case .charge: return "heart.fill"
        case .effort: return "bolt.fill"
        case .rest: return "moon.stars.fill"
        case .hrv: return "waveform.path.ecg"
        case .restingHr: return "heart.circle.fill"
        case .bloodOxygen: return "drop.fill"
        case .respiratory: return "lungs.fill"
        case .steps: return "figure.walk"
        case .weight: return "scalemass.fill"
        case .calories: return "flame.fill"
        case .skinTemp: return "thermometer.medium"
        }
    }

    private func ktile(_ label: String, icon: String, _ value: String, _ unit: String, _ tint: Color, _ frac: Double?,
                       key: String? = nil, detailMetric: MetricDescriptor? = nil, caption: String? = nil,
                       sparkCutoff: String) -> some View {
        let displayValue = Self.tileDisplayValue(value, unit: unit)
        let tile = VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint.opacity(0.72))
                    .frame(width: 14)
                Text(label.uppercased())
                    .font(StrandFont.overlineScaled(10))
                    .tracking(1.0)
                    .foregroundStyle(StrandPalette.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            Text(verbatim: displayValue)
                .font(StrandFont.number(24))
                .foregroundStyle(StrandPalette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            // Optional sub-value caveat (queue 11a): only ever set for an unvalidated candidate fallback
            // (e.g. the SpO₂ strap estimate), so every other `ktile` call site — no `caption` argument —
            // renders byte-identical to before this parameter existed.
            if let caption {
                Text(caption)
                    .font(StrandFont.footnote)
                    .foregroundStyle(StrandPalette.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            LiquidTube(frac: frac ?? 0, tint: tint, height: 9, animated: false,
                       showsHighlight: false, usesCleanFill: true)
            // #430 parity: DETAILED tiles grow the trend graph under the bar, tinted to the metric and
            // windowed to the editor's 1-week / 2-week / 1-month choice (the Android twin). A metric with no
            // windowed series keeps a clear placeholder of the same height so every tile in a detailed row
            // stays equal-height with its bars aligned.
            if keyMetricsDetailed {
                let spark = key.map { windowedSpark($0, cutoff: sparkCutoff) } ?? []
                if spark.count >= 2 {
                    Sparkline(values: spark,
                              gradient: Gradient(colors: [tint.opacity(0.5), tint]))
                        .frame(height: 22)
                        .padding(.top, 6)
                        .accessibilityHidden(true)
                } else {
                    Color.clear.frame(height: 22).padding(.top, 6)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: keyMetricsDetailed ? 154 : 116, alignment: .topLeading)
        .background(NoopPanelSurface(tint: tint, cornerRadius: 18, surfaceOpacity: cardOpacity))
        // #430 parity: tap -> the metric's trend detail (the same Explore dossier its MetricRow pushes).
        // A VALUE push pinned to the exact (key, source) — a closure link off the Today root bypasses the
        // tab's path, so re-tapping Home from the detail could not pop back. A metric with no catalog
        // entry stays inert.
        return Group {
            if let metric = detailMetric ?? key.flatMap({ key in
                Self.metricCatalogByKey[key]
            }) {
                NavigationLink(value: TabRoute.metricSourced(key: metric.key, source: metric.source)) { tile }
                    .buttonStyle(.plain)
            } else {
                tile
            }
        }
    }

    // MARK: - Last workouts

    private var lastWorkoutsSection: some View {
        VStack(spacing: 8) {
            sectionHead("LAST WORKOUTS", trailing: "\(workouts.count) total")
            // EVERY SESSION OF THE DAY, newest first — not only the latest. A morning run and an evening
            // lift are two workouts, and a card that showed one of them was a card that hid the other
            // behind a count.
            if !workouts.isEmpty {
                ForEach(workouts, id: \.startTs) { w in
                    NavigationLink(value: TabRoute.workouts) { workoutCard(w) }
                        .buttonStyle(LiquidPressStyle())
                        // AI feedback: laid OVER the row as a sibling of the link, never inside its label,
                        // so a tap on it opens Coach without also pushing Workouts.
                        .overlay(alignment: .trailing) {
                            WorkoutFeedbackButton(row: w,
                                                  stressStart: workoutStress[WorkoutStressDelta.key(w)]?.start,
                                                  stressEnd: workoutStress[WorkoutStressDelta.key(w)]?.end)
                                .padding(.trailing, 10)
                        }
                }
            } else {
                card {
                    Text("No workouts yet")
                        .font(StrandFont.subhead)
                        .foregroundStyle(StrandPalette.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task(id: workouts.map(WorkoutStressDelta.key).joined(separator: ",")) {
            // The main load's re-appearance rule: the same workouts at the same data, read under a minute
            // ago, are not read again on a switch back to Home; aged, they are read after the tab has drawn.
            let gate = workouts.map(WorkoutStressDelta.key).joined(separator: ",") + "|\(repo.refreshSeq)"
            guard !Self.reappearLoadIsFresh(workoutStressStamp, key: gate) else { return }
            if workoutStressStamp?.key == gate {
                try? await Task.sleep(nanoseconds: Self.staleReloadDelay)
                guard !Task.isCancelled else { return }
            }
            await loadWorkoutStress(workouts)
            if !Task.isCancelled { workoutStressStamp = TodayLoadStamp(key: gate, at: Date()) }
        }
    }

    /// Today's mission, whole and still, under the STATE card.
    /// Tappable: routes to the action its goal names (see `StateMissionNote`).
    private func missionNote(_ mission: String) -> some View {
        StateMissionNote(mission: mission, navigate: { openRoute($0) })
            .padding(.horizontal, 4)
    }

    private func workoutCard(_ w: WorkoutRow) -> some View {
        let recovery = WorkoutCatalog.isRecovery(w.sport)
        let delta = recovery ? workoutStress[WorkoutStressDelta.key(w)] : nil
        return card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(WorkoutSource.displaySport(w.sport)).font(StrandFont.number(15))
                            .foregroundStyle(StrandPalette.textPrimary)
                        Text(workoutSub(w)).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                    }
                    Spacer()
                    if recovery {
                        // A RECOVERY SESSION IS READ BY WHAT IT DID TO STRESS: the opening five minutes
                        // against the closing five. Its effort is near zero by design, and showing it as
                        // a weak workout would read the session backwards.
                        (Text(delta.map { String(format: "%+.1f", $0.change) } ?? TelosType.absent).font(StrandFont.number(15))
                            + Text(" STRESS").font(StrandFont.overlineScaled(9)))
                            .foregroundStyle(delta.map { $0.change <= 0 ? StrandPalette.statusPositive
                                                                       : StrandPalette.statusWarning }
                                             ?? StrandPalette.textPrimary)
                    } else {
                        // EFFORT, on the wearer's own Effort scale, like the hero ring above it. A WHOOP
                        // session still carries WHOOP's measured strain (see `WorkoutSource.preferred`);
                        // it is only shown in the app's units.
                        (Text(effortText(w.strain)).font(StrandFont.number(15))
                            + Text(" EFFORT").font(StrandFont.overlineScaled(9)))
                            .foregroundStyle(StrandPalette.textPrimary)
                    }
                }
                if recovery {
                    Text(delta.map { String(format: "Stress %.1f at the start → %.1f at the end", $0.start, $0.end) }
                         ?? "Stress change needs the strap's heart rate through the session.")
                        .font(StrandFont.caption)
                        .foregroundStyle(StrandPalette.textTertiary)
                } else if let strain = w.strain {
                    // Static: a finished session's effort does not move (§6.2). Only when effort exists —
                    // a session without one draws no bar at all, never an empty "zero" tube.
                    LiquidTube(frac: strain / 100, tint: StrandPalette.effortColor, height: 12, animated: false)
                }
            }
            // Room for the AI-feedback button laid over the row's trailing edge (see lastWorkoutsSection).
            .padding(.trailing, WorkoutFeedbackButton.reservedWidth)
        }
    }

    /// Raise the day's "Optimum reached" notice (the full-screen moment stays — coordinator decision 4).
    ///
    /// HEALTH_V2 H2(b): the TRIGGER is the week plan (`WeekPlanSource.optimumNoticeDue`: an easy / move-hard
    /// day whose load already exceeds the plan's share), no longer the population band. The texts stay on
    /// the wearer's display scale; the target shown is the top of this morning's typical range when known.
    /// H2(c) — never over an illness heads-up — is enforced in `DayAlerts.reachOptimum`.
    private func checkOptimum() {
        guard selectedDayOffset == 0, WeekPlanSource.shared.optimumNoticeDue(todayEffort: heroEffort) else { return }
        let target = effortTarget100.map { UnitFormatter.effortDisplay($0, scale: effortScale) } ?? TelosType.absent
        DayAlerts.shared.reachOptimum(effort: heroEffortText, target: target)
    }

    /// Reads the before/after stress of every recovery session in the list, off the load path.
    private func loadWorkoutStress(_ rows: [WorkoutRow]) async {
        var out: [String: WorkoutStressDelta.Delta] = [:]
        for w in rows where WorkoutCatalog.isRecovery(w.sport) {
            if Task.isCancelled { return }
            if let d = await WorkoutStressDelta.compute(repo: repo, row: w) { out[WorkoutStressDelta.key(w)] = d }
        }
        workoutStress = out
    }

    // MARK: - Data sources

    private var dataSourcesSection: some View {
        VStack(spacing: 8) {
            sectionHead("DATA SOURCES", trailing: "Provenance")
            NavigationLink(value: TabRoute.dataSources) {
                card {
                    VStack(spacing: 12) {
                        HStack {
                            Text("Synced from").font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                            Spacer()
                            HStack(spacing: 4) {
                                Text("View sources").font(StrandFont.subhead).foregroundStyle(StrandPalette.textTertiary)
                                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(StrandPalette.textTertiary)
                            }
                        }
                        LiquidStrapBatteryRow()
                        LiquidSyncStatusRow()
                    }
                }
            }
            .buttonStyle(LiquidPressStyle())
        }
    }

    // MARK: - Reusable chrome

    private func sectionHead(_ title: String, trailing: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(LocalizedStringKey(title)).font(StrandFont.overline).tracking(1.6).foregroundStyle(StrandPalette.textTertiary)
            Spacer()
            Text(LocalizedStringKey(trailing)).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
        }
        .padding(.horizontal, 2)
        .padding(.top, 4)
    }

    private func card<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        content()
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NoopPanelSurface(cornerRadius: 22, surfaceOpacity: cardOpacity))
    }

    // MARK: - Data

    /// WHOOP's own row for the selected day, plus the flames and today's mission.
    ///
    /// SEPARATE from `load()` on purpose: these are the reads that depend on a cloud sync rather than on
    /// a strap refresh, and keying them together meant a sync landing was invisible until the next
    /// unrelated reload.
    private func loadCloudDay() async {
        // A sync only if the last one has gone stale — opening Today is meant to be enough to see a
        // freshly connected account, without a round trip on every appearance.
        await WhoopCloudSync.syncIfStale(repo: repo)
        // O8: refit the Effort → WHOOP-strain calibration (at most once a day) right after a possible sync,
        // and before the @State writes below re-render the rings with it.
        await StrainCalibration.refreshIfDue(repo: repo)

        let key = selectedDayKey
        // NOOP's own VO₂max from training, once a day, before anything reads the level.
        await repo.bankNoopVo2Max(age: profile.age, sex: profile.sex, waistCm: profile.waistCm,
                                  weightKg: profile.weightKg, heightCm: profile.heightCm)
        let own = await repo.noopScores(day: key)
        noopCharge = own.charge
        noopEffort = own.effort
        noopRest = own.rest
        // THE DAY'S OWN SCORE OUTRANKS A REPEAT OF YESTERDAY'S, and that ordering is the whole of this.
        //
        // The carry existed because three dashes over a working strap is worse than last night's real
        // numbers with the date they belong to. But it was reached BEFORE the app's own scoring of
        // today was consulted, so a morning where this app had already scored the night still showed
        // yesterday's cloud figures under a banner apologising for them — a stale number winning over
        // a fresh one, which is the opposite of what the carry is for.
        let ownToday = repo.days.first { $0.day == key }
        let hasOwnScore = ownToday?.recovery != nil || ownToday?.strain != nil
        if let own = await repo.whoopCloudDay(key) {
            cloudDay = own
            cloudIsCarried = false
        } else if selectedDayOffset == 0, hasOwnScore {
            // This app's own figures for today. `heroScores` already falls through to `displayDay` when
            // `cloudDay` is nil, so leaving it nil IS the instruction to use them — and the footer says
            // nothing, because nothing is being carried and nothing is missing.
            cloudDay = nil
            cloudIsCarried = false
        } else if selectedDayOffset == 0, let carried = await repo.whoopCloudCarriedDay(upTo: key) {
            // Nothing from the cloud and nothing of our own yet: repeat the last real day and SAY that
            // is what this is. Today only — a past day that was never scored simply was not.
            cloudDay = carried
            cloudIsCarried = true
        } else {
            cloudDay = nil
            cloudIsCarried = false
        }
        cloudSleepScore = await repo.whoopCloudSleepScore(day: cloudDay?.day ?? key)
        // Today only: the sentences speak of last night and of when the value comes.
        chargeGap = heroCharge == nil && selectedDayOffset == 0
            ? await ChargeGapReader.read(dayKey: key, repo: repo) : nil

        // FORCED. `loadCloudDay` runs on a deliberate refresh — a pull, a day change, a sync landing —
        // and on every one of those the wearer has asked to be brought up to date. The staleness gate
        // still covers the incidental rebuilds, because those do not come through here.
        weather = await WeatherService.refresh(force: true) ?? weather
        let stressByDay = await repo.bankedStressMinutes()
        streaks = Streaks.evaluate(days: repo.days,
                                   stressScoreByDay: await repo.stressScoreByDay(),
                                   journalDays: await repo.journalDays(),
                                   sleepTimesByDay: await repo.sleepTimingsByDay(),
                                   sleepDebtMinByDay: await repo.sleepDebtMinByDay())
        CoachDaySnapshot.streaks = streaks
        await loadStateAndEnergy(stressByDay: stressByDay)
        CoachDaySnapshot.energy = energy
        dailyMission = await coach.ensureDailyMission()?.text
        // Whatever today has earned, at most one at a time. Safe on every appearance: it returns
        // immediately when something is already waiting to be answered or today's list is full.
        await QuestIssuer.issueIfDue(repo: repo, coach: coach)
        // And whatever the fresh data has already FINISHED. Quests close themselves; this is where the
        // day's re-read gets the chance to close them. Not while missions are off.
        if MissionsFeature.enabled { await QuestAutoComplete.run(repo: repo) }
    }


    /// The State card's deficits and the energy bank, from figures the app already holds.
    ///
    /// ONE PASS, because the two share every input: the bank spends the same strain and stress the
    /// deficits name, and reading them twice would let the card and the bar disagree about the day.
    private func loadStateAndEnergy(stressByDay: [String: Double]) async {
        let todayKey = Repository.localDayKey(Date())
        let day = repo.days.last { $0.day == todayKey } ?? repo.days.last
        let stressToday = stressByDay[todayKey]

        // THE ENERGY BANK (energy hand-off A), from figures STAMPED with the day they belong to: anything
        // from another day is dropped inside `EnergyBank.inputs`, so after the 04:00 rollover the bank
        // abstains until today's night is scored instead of opening on yesterday. No fallback to
        // `repo.days.last`, no carried cloud row, and calm is the MEASURED calm the stress curve banks —
        // never derived from stress.
        let energyKey = selectedDayKey
        let cloudKey = cloudIsCarried ? nil : cloudDay?.day
        let ownStrain21 = heroOwnEffort.map { Swift.min(StrainCalibration.strain21(effort100: $0), whoopStrainMax) }
        let wakeMinute = await repo.sleepTimingsByDay(days: 2)[energyKey]?.wakeMinute
        let calmByDay = await repo.bankedCalmMinutes()
        let inputs = EnergyBank.inputs(
            dayKey: energyKey,
            recovery: [EnergyBank.stamp(whoopChargeToday, cloudKey),
                       EnergyBank.stamp(noopCharge, energyKey),
                       EnergyBank.stamp(displayDay?.recovery, displayDay?.day)],
            sleepScore: [EnergyBank.stamp(whoopRestToday, cloudKey),
                         EnergyBank.stamp(noopRest, energyKey)],
            strain21: [EnergyBank.stamp(ownStrain21, energyKey),
                       EnergyBank.stamp(cloudDay?.strain, cloudKey)],
            stressMinutesByDay: stressByDay,
            calmMinutesByDay: calmByDay,
            hoursAwake: EnergyBank.hoursAwake(wakeMinute: wakeMinute, nowMinute: Self.minuteOfDay(Date())))
        energy = EnergyCheckInStore.shared.balance(inputs)

        let hydration = hydrationEnabled
            ? await repo.hydrationTotal(day: todayKey)
            : nil
        let protein = await repo.series(key: NutritionCsvImporter.Keys.proteinG,
                                        source: HealthKitNutritionSourceId,
                                        from: todayKey, to: todayKey).last?.value

        // Days since the last counted session, for the training deficit. Capped at the window the
        // deficit rule cares about, so this never walks a whole history to answer "more than a week".
        // E2: "real training" on the 0–100 Effort axis — the old `>= 8` was the 0–21 threshold and every
        // day clears it now. One constant, shared with the idle-streak quest, so the two cannot drift.
        var since: Int?
        if let last = repo.days.last(where: {
            ($0.exerciseCount ?? 0) > 0 || ($0.strain ?? 0) >= QuestTriggers.trainingDayEffort
        }),
           let lastDate = WhoopCloudApi.localDayDate(last.day) {
            since = Calendar.current.dateComponents([.day], from: lastDate, to: Date()).day
        }

        deficits = DayDeficits.evaluate(
            hydrationML: hydration,
            hydrationGoalML: hydrationEnabled ? repo.hydrationGoalML(profileSex: profile.sex) : nil,
            steps: day?.steps,
            proteinG: protein,
            bodyMassKg: profile.weightKg,
            stressMinutes: stressToday,
            sleepDebtMin: sleepDebtMinutes,
            daysSinceTraining: since)
    }

    /// Ask the platform health store for today's macros, on every refresh.
    ///
    /// iOS-only, and reached through the shell rather than from here: `HealthKitBridge` does not exist on
    /// macOS, and a shared view that reached for a platform store could not compile there. The shell
    /// publishes the result by bumping `nutritionSeq`, which is what the tile reads.
    private func refreshPlatformHealth() async {
        await repo.refreshPlatformNutrition?()
    }

    /// Run whatever slot is due, and show the first thing it produced.
    ///
    /// ONE AT A TIME. Opening the app in the evening with all three un-run should not stack three
    /// sheets; the others stay due and come up on the next appearance.
    private func runDueRituals() async {
        guard ritual == nil else { return }
        // THE 06:40 SLOT SCORES THE DAY BEFORE IT TALKS ABOUT IT.
        //
        // The morning briefing is the first thing the day says, and it was being written from whatever
        // happened to be in memory when Today last appeared — which, first thing in the morning, is
        // yesterday. A forced refresh here recomputes the day's own figures and re-reads the cloud, so
        // the briefing describes today and the hero stops carrying the moment there is something of
        // today's to show. Only the morning slot pays for it; midday and evening run on a day that has
        // already been scored.
        // THE MORNING SLOT IS THE DAILY BRIEF NOW. It runs in the morning flow on the day's first open
        // (see `MorningFlowView`), which also does the forced refresh this used to do here.
        let grounding = RitualGrounding(
            recovery: heroCharge,
            sleepScore: heroRest,
            strain: heroStrain21,
            energy: energy,
            deficits: deficits,
            streaks: streaks)
        for due in DayRitualScheduler.dueRituals() where due != .morning {
            if let result = await DayRitualScheduler.runIfDue(
                due, repo: repo, coach: coach, grounding: grounding) {
                ritual = result
                return
            }
        }
    }

    /// The day's sleep debt in minutes, or nil when there are too few nights to claim one.
    private var sleepDebtMinutes: Double? {
        let nights = repo.days.suffix(SleepDebt.defaultWindowNights).compactMap { $0.totalSleepMin }
        guard nights.count >= 3 else { return nil }
        let need = Streaks.sleepNeedHours * 60
        let balance = nights.reduce(0) { $0 + ($1 - need) }
        return balance < 0 ? -balance : 0
    }

    /// How far behind a deficit is, as a colour. Three bands: worth knowing, worth doing, worth doing now.
    private func deficitTint(_ severity: Double) -> Color {
        switch severity {
        case ..<0.34: return StrandPalette.textTertiary
        case ..<0.67: return StrandPalette.statusWarning
        default: return StrandPalette.statusCritical
        }
    }

    /// Everything `load()` reads that its task id does not carry: the resolved day (the id holds only the
    /// offset, which stays 0 across midnight), the hosted cards, and the profile fields the effort, steps
    /// and hydration figures are computed from.
    private var mainLoadGateKey: String {
        "\(repo.refreshSeq)-\(selectedDayOffset)-\(repo.hydrationSeq)-\(hydrationEnabled)-\(dayCycleModeRaw)"
            + "|\(selectedDayKey)|\(hostedCardsRaw)"
            + "|\(profile.sex)|\(profile.age)|\(profile.hrMaxOverride)|\(profile.stepCounterCalibrated)"
    }

    /// How long a completed load answers a re-appearance with the same inputs.
    private static let reappearReloadWindow: TimeInterval = 60

    /// Whether `stamp` already covers `key` recently enough that a re-appearance need not load again.
    private static func reappearLoadIsFresh(_ stamp: TodayLoadStamp?, key: String) -> Bool {
        guard let stamp, stamp.key == key else { return false }
        return Date().timeIntervalSince(stamp.at) < reappearReloadWindow
    }

    private func load() async {
        // #989: today's hydration total + goal. One metricSeries row + a UserDefaults read, same as classic
        // TodayView.reloadHydration(). Cleared when the feature is off so the card can't show a stale total.
        if hydrationEnabled {
            hydrationTotalML = await repo.hydrationTotal(day: Repository.localDayKey(Date()))
            hydrationGoalML = repo.hydrationGoalML(profileSex: profile.sex)
        } else {
            hydrationTotalML = nil
            hydrationGoalML = nil
        }
        // Resolve the O(days) lookups ONCE here (not on every body re-render): the selected day and the
        // readiness verdict. Both scan repo.days (up to 599 rows); doing it per-render was the stutter.
        let day = resolveDisplayDay()
        cachedDisplayDay = day
        cachedReadiness = ReadinessEngine.evaluate(days: repo.days, today: day?.day)
        // Prior-day vitals carry, resolved ONCE here (never in body). Bound to today's own key so it can't
        // echo today's still-forming row; only on today (a past day's own row is the whole story).
        let tkey = cachedDisplayDay?.day ?? selectedDayKey
        cachedVitalsDay = (selectedDayOffset == 0) ? Repository.lastVitalsDay(days: repo.days, todayKey: tkey) : nil
        cachedRespDay = (selectedDayOffset == 0) ? Repository.lastRespDay(days: repo.days, todayKey: tkey) : nil
        cachedHrvDay = (selectedDayOffset == 0) ? Repository.lastHrvDay(days: repo.days, todayKey: tkey) : nil
        cachedRestingHrDay = (selectedDayOffset == 0) ? Repository.lastRestingHrDay(days: repo.days, todayKey: tkey) : nil
        cachedSkinTempReadingDay = (selectedDayOffset == 0) ? Repository.lastSkinTempReadingDay(days: repo.days, todayKey: tkey) : nil
        // Charge carry (#543) + the honest label, resolved here for the same reason as the two above: the
        // selector below scans repo.days. Calibration nights come from the SAME `RecoveryScorer` helper the
        // classic Today reads, so the two screens agree on when a wearer is genuinely mid-calibration
        // rather than simply lacking a scored night.
        let calNights = (selectedDayOffset == 0)
            ? RecoveryScorer.calibrationNights(nightlyHrv: repo.days.map(\.avgHrv),
                                               dayKeys: repo.days.map(\.day),
                                               hasRecovery: day?.recovery != nil)
            : nil
        let priorScored = TodayView.lastScoredRecoveryDay(
            days: repo.days, selectedDayKey: tkey,
            isToday: selectedDayOffset == 0,
            todayScored: day?.recovery != nil,
            isCalibrating: calNights != nil
        )
        cachedChargeDisplay = ChargeDisplay.resolve(
            todayRecovery: day?.recovery,
            priorScored: priorScored,
            calibrationNights: calNights,
            todayKey: tkey)
        cachedSummaryHistory = SummaryHistoryCache.build(chargeDisplay: cachedChargeDisplay, days: repo.days,
                                                         todayKey: Repository.logicalDayKey(Date()))

        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: selectedLogicalDay)
        let calendarFrom = Int(dayStart.timeIntervalSince1970)
        // today → midnight..now; a past day → its full 24h (a missing morning reads as empty space).
        let calendarTo: Int = selectedDayOffset == 0
            ? Int(Date().timeIntervalSince1970)
            : Int((cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart).timeIntervalSince1970)
        let nextDayKey = Repository.localDayKey(cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart)
        let cycleMarkers = dayCycleMode == .sleepOnset
            ? await repo.exploreSeries(key: DayCycleIntelligenceIntegration.onsetKey, source: "my-whoop") : []
        let from = cycleMarkers.last(where: { $0.day == selectedDayKey }).map { Int($0.value) } ?? calendarFrom
        let toExclusive = cycleMarkers.last(where: { $0.day == nextDayKey }).map { Int($0.value) } ?? calendarTo
        let to = max(from, toExclusive - 1)
        // #1001: in-progress Effort for TODAY, over the SAME window resolved just above (the day-cycle
        // onset when that mode is on, else calendar midnight → now) with the identical params the daily
        // pass uses, so the live number matches what the engine will eventually persist. Below
        // `StrainScorer.minReadings` the scorer returns nil and the read-outs fall back to the stored row
        // — never a fabricated value. A navigated past day clears it.
        let liveStrainLocal: Double?
        if selectedDayOffset == 0 {
            // An EXPLICIT limit, not the 8000 default: that default is chart-sized, and this read is
            // whole-window. `hrSamples` is `ORDER BY ts ASC LIMIT`, so truncation drops the NEWEST rows —
            // at the ~18k HR rows a real day banks, the default covered roughly the first ten hours and the
            // live score silently stopped climbing after that. It failed safe (`effectiveEffort` takes the
            // max, so the stored row simply won) which is why it went unnoticed. 200_000 is what every
            // other whole-window HR consumer already passes.
            let todayHr = await repo.hrSamples(from: from, to: to, limit: 200_000)
            // F5: the user's HRmax override when set, else Tanaka — the SAME resolution the daily pass
            // scores the stored row with, so `effectiveEffort`'s max can't pick whichever HRmax is kinder.
            let maxHR = StrainScorer.effortHRmax(overrideBpm: Double(profile.hrMaxOverride),
                                                 age: Double(profile.age))
            // O7: the WAKING rest the stored row was scored with (only Banister's %HRR reads it).
            let restHR = await repo.wakingRestingHR(day: selectedDayKey,
                                                    sleepRestingHR: day?.restingHr.map(Double.init))
                ?? StrainScorer.defaultRestingHR
            // E1: a whole-DAY integral, so zone 1 only pays while the wearer is MOVING — the same gravity
            // gate the daily pass scores the stored row with, or `effectiveEffort`'s max would let the
            // ungated live number win and the desk-day inflation would stay on the ring.
            let todayGravity = await repo.gravitySamplesUnion(from: from, to: to, limit: 200_000)
            // The day's workouts (memoised; the same read `wkA` below awaits) mark their minutes moving, as
            // the daily pass's bouts do. Scored OFF the main actor — see `TodayView.liveDayStrain`.
            let dayWorkoutRows = await repo.workoutRows()
            let bouts = TodayView.workoutWindows(dayWorkoutRows, from: from, to: to)
            liveStrainLocal = await TodayView.liveDayStrain(hr: todayHr, gravity: todayGravity, bouts: bouts,
                                                            maxHR: maxHR, restingHR: restHR,
                                                            method: PuffinExperiment.effortMethod,
                                                            sex: profile.sex)
        } else {
            liveStrainLocal = nil
        }
        // Written here, not in the batch below: `loadCloudDay`'s energy bank reads it while this runs.
        liveTodayStrain = liveStrainLocal
        if selectedDayOffset == 0, let liveStrainLocal {
            TodayView.publishLiveStrain(liveStrainLocal, day: selectedDayKey)
        }
        // The computed-lane Effort the ring floors on, re-read on EVERY data refresh — not only in
        // `loadCloudDay` (keyed on the cloud tick), which left the ring on the first pass's stale row while
        // the Effort detail read the fresh one after each analysis pass.
        // Charge and Rest go stale the same way, so all three own scores are refreshed together here.
        let ownScores = await repo.noopScores(day: selectedDayKey)
        // The tiers the engine persisted beside the app's own Charge / Rest for this day.
        let noopSource = repo.deviceId + "-noop"
        let newChargeConfidence = Self.telosConfidence(await repo.series(
            key: ScoreConfidence.SeriesKey.charge, source: noopSource, from: selectedDayKey, to: selectedDayKey)
            .last.flatMap { ScoreConfidence.from(ordinal: $0.value) })
        let newRestConfidence = Self.telosConfidence(await repo.series(
            key: ScoreConfidence.SeriesKey.rest, source: noopSource, from: selectedDayKey, to: selectedDayKey)
            .last.flatMap { ScoreConfidence.from(ordinal: $0.value) })
        let newEffortConfidence = Self.telosConfidence(await repo.series(
            key: ScoreConfidence.SeriesKey.effort, source: noopSource, from: selectedDayKey, to: selectedDayKey)
            .last.flatMap { ScoreConfidence.from(ordinal: $0.value) })
        // Today's line from the weekly movement plan, for the STATE card (HEALTH_V2 S3 hand-off).
        let newWeekGuidanceLine = WeekPlanSource.shared.guidance(for: Repository.localDayKey(Date()))?.line

        async let restA = repo.exploreSeries(key: "sleep_performance", source: "my-whoop")
        async let stressA = repo.series(key: "stress", source: "my-whoop")
        async let fitA = repo.exploreSeries(key: "fitness_age", source: "my-whoop")
        async let vo2A = repo.exploreSeries(key: "vo2max_est", source: "my-whoop")
        async let vitA = repo.exploreSeries(key: "vitality", source: "my-whoop")
        async let stepsA = repo.exploreSeries(key: "steps_est", source: "my-whoop")
        // Queue 11a: SpO₂ candidate fallback (see `spo2CandidateByDay`'s declaration).
        async let spo2CandA = repo.exploreSeries(key: "spo2_candidate", source: "my-whoop")
        async let appleA = repo.appleDailyRows()
        async let hrA = repo.hrBuckets(from: from, to: to, bucketSeconds: 300)
        async let wkA = repo.workoutRows()
        // Body weight, the morning weigh-in merged with Apple Health: the tile's value and its spark.
        async let weightA = repo.weightByDay(days: 400)
        // Ask the same cross-source resolver the Classic Today view uses which source actually won each
        // displayed score. Include the exact carried-Charge day; a fixed relative lookback can miss a
        // legitimately old carried score.
        let sourceDayKey = selectedDayKey
        let sourceFromDay = min(sourceDayKey, priorScored?.day ?? sourceDayKey)
        async let chargeSourceA = repo.resolvedSeries(key: "recovery", source: Repository.whoopSource,
                                                      from: sourceFromDay, to: sourceDayKey)
        async let effortSourceA = repo.resolvedSeries(key: "strain", source: Repository.whoopSource,
                                                      from: sourceDayKey, to: sourceDayKey)
        async let restSourceA = repo.resolvedSeries(key: "sleep_performance", source: Repository.whoopSource,
                                                    from: sourceDayKey, to: sourceDayKey)

        let restSeries = await restA
        let stepsSeries = await stepsA
        let restByDay = Dictionary(restSeries.map { ($0.day, $0.value) }, uniquingKeysWith: { _, last in last })
        // Selected day's Rest; tail fallback only at offset 0 (a past day with no row shows nothing) AND
        // only when the tail night is still fresh. #977: a live 5.0 whose sleep never scores (no overnight
        // gravity ⇒ no sleep_performance point ever written) used to pin Rest to the weeks-old series tail
        // forever while Charge advanced; freshness-gate the tail-fallback so a stale tail falls through to
        // the Rest hero's No-Data/calibrating state (same empty treatment Effort uses) instead of freezing.
        let newRestScore = TodayView.freshRestScore(
            todayValue: restByDay[selectedDayKey], lastDay: restSeries.last?.day,
            lastValue: restSeries.last?.value, isTodaySelected: selectedDayOffset == 0,
            todayKey: selectedDayKey)
        // StressModel loops the full history to build its baseline — run it OFF the main actor so a big
        // history doesn't stutter the UI. Snapshot the inputs (value types) into the detached task.
        let storedStress = await stressA
        let daysSnapshot = repo.days

        // #430 parity: the day-keyed series the DETAILED Key-Metrics tiles graph — a trailing CALENDAR
        // window ending on the selected day (not the last-N stored rows, which on an old import showed
        // months-old data as a fresh trend, issue #23). The loader banks the 30-day SUPERSET; the chosen
        // 1-week/2-week/1-month window filters at render (windowedSpark), so a picker change applies without
        // a reload. Keys mirror the metric catalog so a tile's graph, its tap-through detail and Android's
        // Window all read the same signal. Rest reuses the already-loaded sleep_performance series.
        let sparkCutoff = Repository.localDayKey(cal.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart)
        let sparkRows = daysSnapshot.filter { $0.day >= sparkCutoff && $0.day <= selectedDayKey }
        // #616: imported-first calorie spark (the day's imported Apple active energy ?: NOOP's on-device
        // estimate) over the window, so a Health-Connect / Apple-only calorie user gets a trend too —
        // matching the imported-first VALUE. Union of imported days + strap-row days. Mirrors Android's
        // caloriesSpark (windowed caloriesByDay).
        let appleRowsForSpark = await appleA
        // Queue 11a: SpO₂ candidate fallback — day-keyed for the tile's value lookup, windowed for its
        // detailed-mode sparkline below (same shape as `restByDay`/`kSparks["spo2"]` above).
        let spo2CandSeries = await spo2CandA
        let newSpo2CandidateByDay = Dictionary(spo2CandSeries.map { ($0.day, $0.value) }, uniquingKeysWith: { _, last in last })
        var winImportedKcal: [String: Double] = [:]
        for r in appleRowsForSpark where r.day >= sparkCutoff && r.day <= selectedDayKey {
            if let k = r.activeKcal { winImportedKcal[r.day] = max(winImportedKcal[r.day] ?? 0, k) }
        }
        let weightSeries = await weightA
        let newLatestWeight = WeightReading.latest(weightSeries, onOrBefore: selectedDayKey)
        var winOnDeviceKcal: [String: Double] = [:]
        for r in sparkRows { if let k = r.activeKcalEst { winOnDeviceKcal[r.day] = k } }
        let energyKcalSpark: [(String, Double)] = Set(winImportedKcal.keys).union(winOnDeviceKcal.keys).sorted()
            .compactMap { day in (winImportedKcal[day] ?? winOnDeviceKcal[day]).map { (day, $0) } }
        let newSparks: [String: [(String, Double)]] = [
            "recovery": sparkRows.compactMap { r in r.recovery.map { (r.day, $0) } },
            "strain": sparkRows.compactMap { r in r.strain.map { (r.day, $0) } },
            "hrv": sparkRows.compactMap { r in r.avgHrv.map { (r.day, $0) } },
            "rhr": sparkRows.compactMap { r in r.restingHr.map { (r.day, Double($0)) } },
            "spo2": sparkRows.compactMap { r in r.spo2Pct.map { (r.day, $0) } },
            "spo2_candidate": spo2CandSeries.filter { $0.day >= sparkCutoff && $0.day <= selectedDayKey },
            // Added 2026-08-24 (queue 11c follow-up) for the new Skin Temp Key Metrics tile — already
            // loaded on `sparkRows` (`daysSnapshot`), same as every other DailyMetric-column tile above.
            "skin_temp": sparkRows.compactMap { r in r.skinTempDevC.map { (r.day, $0) } },
            "resp_rate": sparkRows.compactMap { r in r.respRateBpm.map { (r.day, $0) } },
            "steps": sparkRows.compactMap { r in r.steps.map { (r.day, Double($0)) } },
            // #616: the Calories tile drew no trend line — this dict had no matching entry, so windowedSpark
            // returned []. Bank the imported-first calorie series (built above) so the sparkline matches the
            // tile's imported-first number and a Health-Connect / Apple-only user gets a trend.
            "energy_kcal": energyKcalSpark,
            "steps_est": stepsSeries.filter { $0.day >= sparkCutoff && $0.day <= selectedDayKey }
                .map { ($0.day, $0.value) },
            "sleep_performance": restSeries.filter { $0.day >= sparkCutoff && $0.day <= selectedDayKey }
                .map { ($0.day, $0.value) },
            "weight": weightSeries.filter { $0.day >= sparkCutoff && $0.day <= selectedDayKey }
                .map { ($0.day, $0.value) },
        ]
        let newStress = await Task.detached(priority: .utility) {
            StressModel(days: daysSnapshot, stored: storedStress)?.score
        }.value
        // History-wide latest banked (not day-scoped) but STALENESS-BOUNDED, exactly as the classic Today
        // tiles are: the newest point of a weekly series is only the current figure while it is still
        // inside the carry window, otherwise the card would render a weeks-old value as today's.
        let carryDay = Repository.logicalDayKey(Date())
        let newFitnessAge = Repository.carriedSeriesValue(await fitA, todayKey: carryDay)
        let newVo2max = Repository.carriedSeriesValue(await vo2A, todayKey: carryDay)   // #1391
        let newVitality = Repository.carriedSeriesValue(await vitA, todayKey: carryDay)
        // Steps is a DAILY metric, so key it to the SELECTED day (like restScore above), not the history-wide
        // latest. Without this, swiping to a past day with no strap step count showed today's estimate (the
        // `.last` value) instead of that day's. Mirrors the classic Today's stepsEstByDay[selectedDayKey].
        let stepsByDay = Dictionary(stepsSeries.map { ($0.day, $0.value) }, uniquingKeysWith: { _, last in last })
        let newStepsEst = stepsByDay[selectedDayKey] ?? (selectedDayOffset == 0 ? stepsSeries.last?.value : nil)
        // Imported Apple Health steps for the SELECTED day (max across rows), the middle tier between the
        // measured strap count and the motion estimate. Health Connect is Android-only, so apple-health is
        // the sole import source on iOS. Mirrors Android `stepsForDay` (#377).
        let newImportedStepsDay = (await appleA).filter { $0.day == selectedDayKey }.compactMap { $0.steps }.max()
        // #616: same-day imported active energy — the calorie fallback when the strap banked no on-device
        // HR estimate for the day, so the tile/card/detail agree (imported-first, mirrors steps).
        let newImportedActiveKcalDay = (await appleA).filter { $0.day == selectedDayKey }.compactMap { $0.activeKcal }.max()
        // Awaited ONCE: the timestamps and the means have to come from the same read, or the segments
        // would describe a different series than the one drawn.
        let hrBuckets = await hrA
        let newHrValues = hrBuckets.map { $0.bpm }
        let newHrSegments = hrGapSegments(bucketTs: hrBuckets.map { $0.ts }, bucketSeconds: 300)
        let newWorkouts = (await wkA).filter { $0.startTs >= from && $0.startTs < to }

        let (chargeSource, effortSource, restSource) = await (chargeSourceA, effortSourceA, restSourceA)
        let sourceResolutions = [
            ("recovery", chargeSource),
            ("strain", effortSource),
            ("sleep_performance", restSource),
        ]
        var providers: [String: ScoreInputProvider] = [:]
        for (metric, resolution) in sourceResolutions {
            let selectedPoint = resolution.points.last(where: { $0.day == sourceDayKey })
            let winner = selectedPoint
                ?? (metric == "recovery"
                    ? priorScored.flatMap { prior in resolution.points.last(where: { $0.day == prior.day }) }
                    : nil)
            if let winner {
                providers[metric] = await repo.scoreInputProvider(
                    resolvedSource: winner.source,
                    day: winner.day,
                    metricKey: metric
                )
            }
        }

        // #today-hosted-cards: build the shared SleepModel that backs the hosted sleep cards, but ONLY when
        // at least one sleep-origin card is actually hosted — otherwise Today pays no extra Repository cost.
        // The inputs (allSleepSessions / habitualMidsleepSec / sessionMotions) are loaded exactly as the
        // Sleep tab loads them, then handed to the SAME pure `SleepModel.build`, so a hosted card renders
        // numbers byte-identical to the Sleep tab. Reused by every SleepModel-backed hosted card (built once).
        let sleepOrigin = String(localized: "Sleep")
        let newHostedSleepModel: SleepModel?
        if HostedCardPrefs.decodeEnabled(hostedCardsRaw).contains(where: { $0.origin == sleepOrigin }) {
            let hostedSessions = await repo.allSleepSessions()
            let hostedHabitual = await repo.habitualMidsleepSec()
            let hostedMotion = await repo.sessionMotions(sessions: hostedSessions)
            newHostedSleepModel = SleepModel.build(SleepModelInputs(
                days: repo.days,
                sleeps: repo.sleeps,
                allSessions: hostedSessions,
                importedSleep: repo.importedSleep,
                habitualMidsleepSec: hostedHabitual,
                motionByStart: hostedMotion))
        } else {
            newHostedSleepModel = nil
        }

        // #2040: and today's stress, on the same "only when hosted" rule.
        let newHostedStressHours: [DaytimeStress.HourPoint] = HostedCardPrefs.decodeEnabled(hostedCardsRaw).contains(.stressToday)
            ? (await StressDayCurve.today(repo: repo)?.result.timeline ?? [])
            : []
        // And the Asleep-duration card's trend, on the same rule (a pure function of `repo.days`).
        let newHostedAsleepDuration: AsleepDurationData? = HostedCardPrefs.decodeEnabled(hostedCardsRaw).contains(.asleepDuration)
            ? AsleepDurationData.build(days: repo.days)
            : nil

        // PERF (loading): ONE write for everything read after the first await. Assigned as each read
        // landed, every await in between let SwiftUI commit and re-run all of Today's body, a dozen
        // passes per load while the push / scroll was running. The values are the same; they land
        // together. The caches above stay early: `loadCloudDay` reads them while this is still running.
        noopEffort = ownScores.effort
        noopCharge = ownScores.charge
        noopRest = ownScores.rest
        chargeConfidence = newChargeConfidence
        restConfidence = newRestConfidence
        effortConfidence = newEffortConfidence
        latestWeight = newLatestWeight
        weekGuidanceLine = newWeekGuidanceLine
        restScore = newRestScore
        spo2CandidateByDay = newSpo2CandidateByDay
        kSparks = newSparks
        stress = newStress
        fitnessAge = newFitnessAge
        vo2max = newVo2max
        vitality = newVitality
        stepsEst = newStepsEst
        importedStepsDay = newImportedStepsDay
        importedActiveKcalDay = newImportedActiveKcalDay
        hrValues = newHrValues
        hrSegments = newHrSegments
        workouts = newWorkouts
        heroProviderByMetric = providers
        hostedSleepModel = newHostedSleepModel
        hostedStressHours = newHostedStressHours
        hostedAsleepDuration = newHostedAsleepDuration

        // First load done — bring the hero gauges + sky to life now the launch churn has settled.
        if !dataLoaded { withAnimation(.easeIn(duration: 0.4)) { dataLoaded = true } }
    }

    // MARK: - Derived (sync, off repo.today / repo.days)

    /// Cached in load() — ReadinessEngine.evaluate scans the full history and was invoked ~3× per body
    /// pass (readinessWord + synthLine + readiness.summary). The fallback runs only in the brief window
    /// before the first load() populates the cache.
    private var readiness: ReadinessEngine.Readiness {
        cachedReadiness ?? ReadinessEngine.evaluate(days: repo.days, today: cachedDisplayDay?.day)
    }

    /// One card-level provenance label. Identical winners collapse to one name; mixed scores show at most
    /// two distinct winners in Charge / Effort / Rest order so the compact badge stays readable.
    private var heroSourceLabel: String? {
        Self.heroSourceLabel(
            providers: ["recovery", "strain", "sleep_performance"].compactMap { heroProviderByMetric[$0] })
    }

    /// Pure aggregation seam for the Liquid hero. The provider mapper names the sensors/imports that
    /// supplied the score inputs; identical names collapse and the compact badge is capped at two.
    static func heroSourceLabel(providers: [ScoreInputProvider]) -> String? {
        var seen = Set<String>()
        var labels: [String] = []
        for provider in providers {
            let label = TodayView.todayScoreProviderLabel(
                sourceId: provider.sourceId,
                brand: provider.brand
            )
            if seen.insert(label).inserted { labels.append(label) }
            if labels.count == 2 { break }
        }
        return labels.isEmpty ? nil : labels.joined(separator: " + ")
    }

    private var readinessWord: String? {
        switch readiness.level {
        case .primed: return String(localized: "Push")
        case .balanced: return String(localized: "Maintain")
        case .strained, .rundown: return String(localized: "Rest")
        case .insufficient: return nil
        }
    }

    /// The calibration reason under the summary card's progress line — from the load() cache when it was
    /// built for the current logical day and the current Charge state, else computed live exactly as before.
    private var summaryCalibrationReason: String? {
        let today = Repository.logicalDayKey(Date())
        if let cache = cachedSummaryHistory, cache.todayKey == today, cache.chargeDisplay == chargeDisplay {
            return cache.calibrationReason
        }
        return chargeDisplay.calibrationReason(
            dayKeys: repo.days.map(\.day), nightlyHrv: repo.days.map(\.avgHrv), today: today)
    }

    /// Nights since the newest valid night (#612) — from the load() cache when it was built for the current
    /// logical day, else computed live exactly as before.
    private var summaryStaleNights: Int? {
        let today = Repository.logicalDayKey(Date())
        if let cache = cachedSummaryHistory, cache.todayKey == today { return cache.staleNights }
        return Baselines.nightsSinceNewestValidNight(dayKeys: repo.days.map(\.day),
                                                     nightlyHrv: repo.days.map(\.avgHrv),
                                                     today: today)
    }

    private var synthLine: String {
        // #612: when still calibrating BECAUSE the strap stopped delivering nights (connected, but no new
        // night for > staleDays), say so directly instead of "still learning your baseline" — the honest
        // calibrating state with its reason attached. `stale` is always > staleDays (14), so always plural.
        if readiness.level == .insufficient,
           let stale = summaryStaleNights,
           stale > Baselines.staleDays {
            return String(localized: "No new nights from your strap for \(stale) days. Check it's connected and saving data.")
        }
        switch readiness.level {
        case .primed: return String(localized: "You're primed. A hard session should land well today.")
        case .balanced: return String(localized: "You're in a good spot for training.")
        case .strained: return String(localized: "Signals are down a touch. Keep it easy today.")
        case .rundown: return String(localized: "Several recovery signals are down. Prioritise rest today.")
        case .insufficient: return String(localized: "Still learning your baseline. A few more nights and this fills in.")
        }
    }

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        return h < 12 ? String(localized: "Good morning")
            : h < 17 ? String(localized: "Good afternoon")
            : String(localized: "Good evening")
    }

    // Measured strap count ?: imported Apple Health count ?: motion estimate — the same precedence the
    // detail routing follows below, so the tapped-through source always matches the number shown (#377).
    /// Which step figure this day gets and whether it may be shown as a MEASUREMENT — the SAME shared
    /// resolution the classic Today tile uses (§4.7: one concern, every call path). The strap's @57 counter
    /// total is `ticks ÷ stepTicksPerStep`, and that divisor is 1.0 until someone calibrates it, so an
    /// uncalibrated counter is an estimate and both paths are clamped to `StepsEstimateEngine.maxDailySteps`.
    private var stepsSource: TodayView.StepsTileSource? {
        TodayView.stepsTileSource(strapCounter: displayDay?.steps,
                                  counterCalibrated: profile.stepCounterCalibrated,
                                  phoneSameDay: importedStepsDay,
                                  motionEstimate: stepsEst.map { Int($0.rounded()) })
    }

    private var stepCount: Double? { stepsSource.map { Double($0.steps) } }

    /// The honesty caption under the steps tile: nothing for a measured count, the shared "est. · not
    /// calibrated" line for a raw counter total, a bare "est." for the motion estimate.
    private var stepsCaption: String? {
        switch stepsSource {
        case .measured, nil: return nil
        case .uncalibratedCounter: return TodayView.uncalibratedCounterCaption
        case .motionEstimate: return String(localized: "est.")
        }
    }

    private var stepsDetailMetric: MetricDescriptor? {
        MetricCatalog.todayStepsMetric(hasMeasuredSteps: displayDay?.steps != nil,
                                       hasImportedSteps: importedStepsDay != nil)
    }

    private var stepsDetailKey: String { stepsDetailMetric?.key ?? "steps_est" }
    private var stepsDetailSource: String { stepsDetailMetric?.source ?? "my-whoop" }

    // #616: calories resolved IMPORTED-FIRST (the day's imported Apple active energy — the figure these
    // surfaces already showed — else NOOP's on-device HR estimate `activeKcalEst`) — one number across the
    // tile, card and the detail it taps to. Mirrors the steps precedence above.
    private var caloriesCount: Double? {
        importedActiveKcalDay ?? displayDay?.activeKcalEst
    }

    private var caloriesDetailMetric: MetricDescriptor? {
        MetricCatalog.todayCaloriesMetric(hasImportedKcal: importedActiveKcalDay != nil,
                                          hasOnDeviceKcal: displayDay?.activeKcalEst != nil)
    }

    private var caloriesDetailKey: String { caloriesDetailMetric?.key ?? "energy_kcal" }
    private var caloriesDetailSource: String { caloriesDetailMetric?.source ?? "my-whoop" }

    private var liveHour: Double {
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        return Double(c.hour ?? 0) + Double(c.minute ?? 0) / 60
    }

    // MARK: - Formatting

    private func frac(_ v: Double?) -> Double? { v.map { max(0, min(1, $0 / 100)) } }
    private func fracOver(_ v: Double?, _ over: Double) -> Double? { v.map { max(0, min(1, $0 / over)) } }

    /// What a tile shows when the metric has no value. One constant rather than a dash repeated at each
    /// site, because the unit-suppression below has to recognise it.
    static let noValueDash = TelosType.absent

    /// Join a formatted tile value with its unit, dropping the unit when there is no value.
    ///
    /// #492 and the `–%` it left behind: a missing metric rendered its placeholder AND its unit, so an
    /// empty Strain tile read `–%`, which parses as "minus percent" rather than "no data". Android has
    /// had the guard all along (`unit = if (restScore != null) "%" else ""`, and `withUnit`'s NO_DATA
    /// check); this is the iOS twin of it. `%` binds tight, every other unit takes a space.
    static func tileDisplayValue(_ value: String, unit: String) -> String {
        guard !unit.isEmpty, value != noValueDash else { return value }
        return unit == "%" ? value + unit : value + " " + unit
    }

    private func intText(_ v: Double?) -> String { v.map { String(Int($0.rounded())) } ?? Self.noValueDash }

    private func unitText(_ v: Double?, _ unit: String, decimals: Int = 0) -> String {
        guard let v else { return Self.noValueDash }
        let n = decimals > 0 ? String(format: "%.\(decimals)f", locale: AppLanguage.activeLocale, v) : String(Int(v.rounded()))
        return unit.isEmpty ? n : "\(n) \(unit)"
    }

    private var stressText: String { stress.map { String(Int($0.rounded())) } ?? String(localized: "Calibrating") }

    private var sleepText: String {
        guard let m = displayDay?.totalSleepMin else { return TelosType.absent }
        return "\(Int(m) / 60)h \(Int(m) % 60)m"
    }

    private var stepsText: String {
        guard let s = stepCount else { return TelosType.absent }
        return Self.stepsFormatter.string(from: NSNumber(value: Int(s))) ?? "\(Int(s))"
    }

    /// Built once: a `NumberFormatter` is expensive to create and `stepsText` is read on every render.
    /// `.autoupdatingCurrent` tracks the same current locale a fresh formatter picked up each time.
    private static let stepsFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = .autoupdatingCurrent
        return f
    }()

    // °C / °F for the Skin Temp card, resolved exactly the way the other six screens that show a
    // temperature resolve it (TodayView, FullDayChartView, MetricExplorerView x2, SettingsView,
    // HealthView): the explicit override when set, else derived from the unit system. Liquid Today was
    // the ONLY one of them missing it — which is why its Skin Temp card could not honour the preference
    // even once it had a value to show (#1627).
    @AppStorage(UnitPrefs.systemKey) private var unitSystemRaw = UnitSystem.metric.rawValue
    private var unitSystem: UnitSystem { UnitSystem(rawValue: unitSystemRaw) ?? .metric }
    @AppStorage(UnitPrefs.distanceSystemKey) private var distanceSystemRaw = ""
    private var distanceUnitSystem: UnitSystem {
        UnitPrefs.resolveDistance(system: unitSystem, override: distanceSystemRaw)
    }
    @AppStorage(UnitPrefs.temperatureKey) private var temperatureRaw = ""
    @AppStorage(UnitPrefs.skinTempDisplayKey) private var skinTempDisplayRaw = ""   // #1846
    private var temperatureUnit: TemperatureUnit {
        UnitPrefs.resolveTemperature(system: unitSystem, override: temperatureRaw)
    }

    // The user's Effort display scale (#268), 0–100 by default or the WHOOP 0–21 axis if chosen — the SAME
    // preference the Workouts screen + Trends read, so a workout's Effort number is identical everywhere.
    @AppStorage(UnitPrefs.effortScaleKey) private var effortScaleRaw = EffortScale.hundred.rawValue
    private var effortScale: EffortScale { UnitPrefs.resolveEffortScale(effortScaleRaw) }

    /// The Effort this view should show: the live in-progress score when it beats the stored row, else the
    /// row (#1001). `StrainScorer.effectiveEffort` holds the never-drop floor and the live/stored
    /// preference and is shared with the Kotlin twin, so the two platforms cannot resolve Effort
    /// differently. `d` for today is always today's row or nil, never a prior day, so the floor cannot
    /// resurrect a stale day — it only stops a read-out dropping below what today has already earned.
    private func effortStrain(_ d: DailyMetric?) -> Double? {
        StrainScorer.effectiveEffort(live: selectedDayOffset == 0 ? liveTodayStrain : nil, stored: d?.strain)
    }

    private func effortText(_ s: Double?) -> String {
        guard let s else { return Self.noValueDash }
        // Route through the shared formatter instead of hardcoding *21: a default (0–100) user was shown the
        // WHOOP-scaled number here while the hero + Workouts table showed 0–100, two numbers for one workout.
        return UnitFormatter.effortDisplay(s, scale: effortScale)
    }

    private func workoutSub(_ w: WorkoutRow) -> String {
        var parts: [String] = []
        let secs = w.durationS ?? Double(max(w.endTs - w.startTs, 0))
        parts.append("\(Int(secs / 60)) min")
        if let dm = w.distanceM, dm > 0 {
            parts.append(UnitFormatter.distanceFromMeters(dm, system: distanceUnitSystem))
        }
        if let k = w.energyKcal { parts.append("\(Int(k.rounded())) kcal") }
        return parts.joined(separator: " · ")
    }

    private var dateLine: String {
        // #1013: localize the sub-header date. The old en_US_POSIX "EEEE, d MMMM" formatter forced English
        // weekday + month names regardless of the UI language. A locale-aware field template localizes both
        // the names AND the field order (e.g. fr "mercredi 4 juillet") in the user's locale.
        return selectedLogicalDay.formatted(
            .dateTime.weekday(.wide).day().month(.wide).locale(AppLanguage.activeLocale))
    }

    /// Provenance caption for the recovery-vitals card, keyed on the row a vital actually came from — NOT a
    /// hardcoded "yesterday". If ANY shown vital fell back to `vitalsDay` (today's own value is nil and the
    /// carried row supplies it), it stamps that row's date via the shared `TodayView.carriedCaption`, so a
    /// genuine post-rollover carry reads "Last night · <date>" and a weeks-old carry relabels to
    /// "Latest sleep · <date>" (#779) instead of a false "Last night". When every shown vital is today's
    /// own (or there's nothing to carry), it returns nil — the card must not claim "Last night" at all.
    private var vitalsProvenanceLine: String? {
        // Each vital can carry from a DIFFERENT row (#1842), so the one card-level footnote stamps the
        // OLDEST row any SHOWN carried vital came from — erring old is the only safe direction for a caption
        // whose job is to stop a stale read passing as today's, and it keeps the "Latest sleep" relabel
        // (#779) firing on the value that actually is weeks old. A row counts only if it SUPPLIED the value.
        let fromHrv: DailyMetric? = (displayDay?.avgHrv == nil && hrvDay?.avgHrv != nil) ? hrvDay : nil
        let fromRhr: DailyMetric? = (displayDay?.restingHr == nil && restingHrDay?.restingHr != nil) ? restingHrDay : nil
        let fromResp: DailyMetric? = (displayDay?.respRateBpm == nil && vitalsDay?.respRateBpm != nil) ? vitalsDay : nil
        let sources: [DailyMetric] = [fromHrv, fromRhr, fromResp].compactMap { $0 }
        guard let carried = sources.min(by: { $0.day < $1.day }) else { return nil }
        return TodayView.carriedCaption(priorDayKey: carried.day,
                                        todayKey: displayDay?.day ?? selectedDayKey)
    }
}

/// Carries the Today scroll's top overscroll offset up to the view for the custom liquid pull-to-refresh.
private struct PullOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

// MARK: - TELOS wordmark (centred, with a tap easter egg)

/// The subtle TELOS wordmark. Built as a row of letters (not `Text(...).tracking()`, which adds a
/// trailing gap after the last glyph and pushes the word off-centre), so it sits DEAD centre. Tap it
/// for a little easter egg: it plays one of several random one-shot animations — wiggle, shake, flip,
/// spin, bounce, or a jelly squash — with a light haptic.
private struct LiquidWordmark: View {
    @State private var rot = 0.0      // z-rotation (wiggle / spin)
    @State private var scaleX = 1.0   // horizontal scale (jelly squash)
    @State private var scaleY = 1.0   // vertical scale (bounce / jelly)
    @State private var dx = 0.0       // horizontal offset (shake)
    @State private var flip = 0.0     // y-axis 3D flip
    @State private var token = 0      // drives the tap haptic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var motion = NoopMotionState.shared

    var body: some View {
        // The V2 wordmark ("T E L O S"); its subline sits on its own line under the header controls.
        TelosWordmark(showsSubline: false)
        .rotationEffect(.degrees(rot))
        .scaleEffect(x: scaleX, y: scaleY)
        .offset(x: dx)
        .rotation3DEffect(.degrees(flip), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
        .contentShape(Rectangle())
        .onTapGesture { playRandomEgg() }
        .liquidTapHaptic(trigger: token)
        // NOT full-width: it sits in a ZStack over the header controls, and a full-width hit area would
        // swallow their taps. The word alone takes the easter-egg tap.
    }

    /// The easter egg: one of several one-shot animations at random. The oscillating ones (wiggle/shake/
    /// squash) kick the value to an extreme then let an under-damped spring settle it back through zero,
    /// which reads as a natural wobble without hand-authored keyframes.
    private func playRandomEgg() {
        token &+= 1
        // Reduce Motion / Low Power / quiet motion (§7.5): the haptic answers the tap, nothing moves.
        guard !motion.poseStill(reduceMotion) else { return }
        switch Int.random(in: 0..<6) {
        case 0: // wiggle
            rot = -14
            withAnimation(.spring(response: 0.5, dampingFraction: 0.28)) { rot = 0 }
        case 1: // shake
            dx = -12
            withAnimation(.spring(response: 0.45, dampingFraction: 0.26)) { dx = 0 }
        case 2: // flip
            withAnimation(.easeInOut(duration: 0.6)) { flip += 360 }
        case 3: // spin
            withAnimation(.easeInOut(duration: 0.55)) { rot += 360 }
        case 4: // bounce
            scaleX = 1.28; scaleY = 1.28
            withAnimation(.spring(response: 0.5, dampingFraction: 0.42)) { scaleX = 1; scaleY = 1 }
        default: // jelly (squash + stretch)
            scaleX = 1.35; scaleY = 0.7
            withAnimation(.spring(response: 0.5, dampingFraction: 0.3)) { scaleX = 1; scaleY = 1 }
        }
    }
}

// MARK: - Hero score cell (count-up number over a filling vessel, tap-to-splash)

/// One of the three hero scores (Charge / Effort / Rest). The vessel fills from empty and the number
/// COUNTS UP to the value when data lands; tapping the gauge itself splashes (the number is
/// hit-transparent so the tap reaches the vessel). The label row taps through to the scoring guide.
private struct HeroScoreCell: View {
    static let vesselDiameter: CGFloat = 96

    let label: String
    let score: Double?            // on whatever scale the caller passes (nil = no data yet)
    let tint: Color
    let animated: Bool
    let onGuide: () -> Void
    // The scale `score` is already expressed on — 100 for Charge/Rest, or the user's chosen Effort scale
    // max (100 or 21, #45) — so the vessel fill matches the displayed number.
    var maxValue: Double = 100
    // Decimal places for the displayed number. 0 keeps the whole-number scores; the WHOOP 0–21 Effort
    // scale passes 1 to match the app-wide one-decimal `effortDisplay` convention (#45).
    var decimals: Int = 0
    /// Where the GAUGE taps through to, or nil to keep the ring inert (#1995).
    ///
    /// Same `TabRoute.metric(key)` the Recovery Vitals rows use, so a ring and the Key-Metrics tile for
    /// the same score land on the identical dossier rather than diverging. The LABEL keeps its own job:
    /// it opens the scoring guide, which is this screen's only route to that explainer.
    var detailRoute: TabRoute? = nil

    /// The gauge, linked when there is somewhere to go.
    ///
    /// Built here rather than inline so the linked and plain forms stay in one place and the body reads
    /// as three stacked elements rather than a branch.
    @ViewBuilder
    private var gaugeView: some View {
        let gauge = LiquidScoreGauge(
            score: score,
            tint: tint,
            diameter: Self.vesselDiameter,
            animated: animated,
            maxValue: maxValue,
            decimals: decimals,
            tapPassesThrough: detailRoute != nil
        )
        if let detailRoute {
            NavigationLink(value: detailRoute) { gauge }
                .buttonStyle(LiquidPressStyle())
                // The ring is what shows the NUMBER, so its spoken label carries the number too. Without
                // this a VoiceOver user hears only the metric name on the element displaying the value,
                // while the label below it reads the score, which is backwards.
                .accessibilityLabel(Text("\(label), \(spokenScore)"))
                .accessibilityHint(Text("Opens the trend and readings"))
        } else {
            gauge
        }
    }

    /// The score as VoiceOver should say it, matching the label row's own phrasing.
    private var spokenScore: String {
        guard let score else { return String(localized: "no data yet") }
        return decimals > 0
            ? String(format: "%.\(decimals)f", locale: AppLanguage.activeLocale, score)
            : String(Int(score.rounded()))
    }

    var body: some View {
        VStack(spacing: 7) {
            gaugeView
            Button(action: onGuide) {
                HStack(spacing: 3) {
                    // #74: one line, shrink-to-fit rather than wrap under large Dynamic Type (mirrors the
                    // score number above) so CHARGE/EFFORT/REST never grow the hero card to two lines.
                    Text(label.uppercased()).font(StrandFont.overline).tracking(1.6)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).opacity(0.6)
                }
                // Theme-aware hero label (#1160): normal text token — readable on Dark and Light
                // panel surfaces alike (was onDark* when the hero fill was pinned dark).
                .foregroundStyle(StrandPalette.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("\(label), \(spokenScore). See how it is scored."))
        }
        .frame(maxWidth: .infinity)
    }
}


// MARK: - Scene controls (LiveState-isolated leaves)

/// The liquid pull-to-refresh vessel + a "Syncing…" label. A pure gesture affordance: it answers "did my
/// pull do anything", and nothing else.
///
/// It used to ALSO hold itself up for the whole of `live.backfilling`, because `ble.syncNow()` kicks off a
/// BLE history offload that far outlives the local `refreshing` flag (which flips false ~350ms after the
/// pull releases), and at the time the only other feedback was the easy-to-miss header `SyncStatusChip`.
/// `LiquidBatteryButton` is now that feedback — an ambient, always-on-screen signal that carries a live
/// chunk count — so the long tail belongs there and the vessel hands off to it instead of shadowing it.
/// Two surfaces reporting one signal is what this replaces: a 64pt banner AND a morphing header, both
/// running their own 60Hz clock (`LiquidVessel` has one too) for the same multi-hour offload.
///
/// No longer reads LiveState at all, so it is no longer an isolated leaf — there is nothing left to
/// isolate it from.
/// A completed Today load: the inputs it read and when.
private struct TodayLoadStamp {
    let key: String
    let at: Date
}

private struct LiquidRefreshIndicator: View {
    /// Observed HERE only: Today holds it without observing, so a pull re-renders just this indicator.
    @ObservedObject var pull: LiquidPullOffset
    let pullThreshold: CGFloat
    let refreshing: Bool
    let liquidHeart: Color

    private var pullY: CGFloat { pull.y }
    private var progress: CGFloat { min(1, max(0, pullY / pullThreshold)) }

    var body: some View {
        ZStack {
            if refreshing {
                VStack(spacing: 6) {
                    LiquidVessel(value: 0.6, tint: liquidHeart, animated: true)
                        .frame(width: 34, height: 34)
                    Text("Syncing…")
                        .font(StrandFont.caption)
                        .foregroundStyle(StrandPalette.textSecondary)
                }
            } else if pullY > 2 {
                LiquidVessel(value: progress, tint: liquidHeart, animated: false)
                    .frame(width: 30, height: 30)
                    .opacity(progress)
                    .scaleEffect(0.7 + 0.3 * progress)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: refreshing ? 64 : min(pullY, pullThreshold * 1.15))
        .animation(.easeOut(duration: 0.22), value: refreshing)
    }
}

/// The ONE debounce for the raw "a sync is happening" signal, for any surface that reflects it.
///
/// `live.backfilling` toggles false→true between EVERY offload chunk (`exitBackfilling` at each
/// HISTORY_END → auto-continue re-kick → `beginBackfill`), with a real BLE round-trip gap in between, and
/// a deep backlog is up to ~24 chunks in ONE connection (#594 raised the auto-continue cap 6→24). Bound
/// straight to that signal, an indicator strobes in and out on every chunk boundary. (The MenuBar header
/// pins a constant height for the same reason — see MenuBarContent.)
///
/// Rises INSTANTLY, and falls only after riding out `syncIndicatorSignalDebounceNanoseconds` with no new
/// chunk. Written once on purpose: this existed as two hand-rolled copies with the delay spelled two
/// different ways, and the failure mode of letting them drift — an indicator that flickers only against a
/// strap carrying hours of history — is not reproducible at a desk.
private struct DebouncedSyncSignal: ViewModifier {
    let raw: Bool
    @Binding var debounced: Bool
    @State private var hideTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onAppear { apply(raw) }
            .onChangeCompat(of: raw) { apply($0) }
            .onDisappear { hideTask?.cancel() }
    }

    private func apply(_ raw: Bool) {
        hideTask?.cancel()
        guard !raw else {
            debounced = true                        // a sync is active — show at once
            return
        }
        guard debounced else { return }
        // Might just be the gap between two chunks — wait it out; a new chunk cancels this.
        hideTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: StrandMotion.syncIndicatorSignalDebounceNanoseconds
            )
            guard !Task.isCancelled else { return }
            debounced = false
        }
    }
}

private extension View {
    /// Drive `debounced` from the raw sync signal through the shared debounce above.
    func debouncedSyncSignal(_ raw: Bool, into debounced: Binding<Bool>) -> some View {
        modifier(DebouncedSyncSignal(raw: raw, debounced: debounced))
    }
}

/// The liquid pull's clamped top overscroll. A reference Today holds in `@State` WITHOUT observing, so
/// the per-frame drag only invalidates `LiquidRefreshIndicator`, which observes it.
final class LiquidPullOffset: ObservableObject {
    @Published var y: CGFloat = 0
}

/// Gap between the round Today-header controls. iOS tightens it so the sync capsule has room to expand
/// on a phone-width header without crowding the day title; macOS has the window width to spare, so it
/// opens the cluster up instead of paying for space it does not need.
#if os(iOS)
private let headerClusterSpacing = NoopMetrics.space1
#else
private let headerClusterSpacing = NoopMetrics.space3
#endif

private struct LiquidAddButton: View {
    @EnvironmentObject var router: NavRouter
    var body: some View {
        Button { router.requestQuickActions() } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(StrandPalette.textPrimary)
                .frame(
                    width: NoopMetrics.compactControlSize,
                    height: NoopMetrics.compactControlSize
                )
        }
        .nativeLiquidGlassHeaderButton()
        .accessibilityLabel("Quick actions")
    }
}

/// Shared quiet, full-width navigation affordance used for a secondary dashboard destination.
/// The containing NavigationLink owns the destination and pressed interaction; this view owns one
/// consistent token-based surface, typography, geometry, and trailing chevron.
private struct LiquidFullWidthNavigationAction: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        HStack(spacing: NoopButtonMetrics.iconSpacing) {
            Text(title)
                .font(StrandFont.subhead.weight(.semibold))
            Spacer(minLength: NoopMetrics.space2)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(StrandPalette.accent)
        .padding(.horizontal, NoopButtonMetrics.hPadding)
        .frame(maxWidth: .infinity)
        .frame(height: NoopButtonMetrics.height)
        .frame(minHeight: NoopButtonMetrics.minHitTarget)
        .contentShape(Rectangle())
        .background(NoopPanelSurface(cornerRadius: NoopButtonMetrics.cornerRadius))
        .clipShape(RoundedRectangle(cornerRadius: NoopButtonMetrics.cornerRadius, style: .continuous))
    }
}

/// The live heart-rate readout leaf. Owns LiveState so the ~1 Hz HR notifies re-render ONLY this card,
/// never the whole Today (the isolation the classic Today depends on). Keeps its own rolling buffer of
/// live samples, shows the current bpm live with a beat-by-beat trace, and falls back to today's banked
/// 5-minute trace when the strap isn't streaming.
private struct LiquidLiveHR: View {
    var tint: Color
    var fallback: [Double]        // today's banked 5-minute buckets — shown when there's no live stream
    /// Line identity for [fallback] only (#2082). The live series is 1 Hz and contiguous by construction,
    /// so it passes nil and draws exactly as before; the banked buckets skip the hours nothing was
    /// recorded, and without this the sparkline joined across them as though the day were continuous.
    var fallbackSegments: [String] = []
    var animated: Bool

    /// NOT observed: `LiveState` publishes on every R-R packet, gravity frame, frame-type change and — during
    /// a history offload — every chunk, and this card needs two of its fields. Observing it re-drew the
    /// trace (a Canvas plus the min/avg/max scan) at the strap's frame rate, dozens of times a second
    /// during a backfill. `connected` and `heartRate` are mirrored from de-duplicated publishers instead;
    /// the 1 Hz sample clock below is the card's only other driver.
    @Environment(\.appModelRef) private var appModelRef
    @State private var connected = false
    @State private var heartRate: Int?
    @State private var samples: [Double] = []
    /// On screen. The Home tab stays alive behind the other tabs (and under a pushed screen), and this
    /// card's clock kept banking — and re-rendering the card — every second nobody could see it.
    @State private var visible = false
    /// When the card went out of sight, so the trace can tell a glance away from a real absence.
    @State private var hiddenAt: Date?
    @State private var beat = false
    private let maxSamples = 90   // ~1.5 min of 1 Hz live HR, enough to read the shape
    /// The 1 Hz sampling clock for the trace — the same fix HealthView's hero already carries (#941),
    /// which this card never got. The buffer used to append only when `live.heartRate` CHANGED, and BOTH
    /// HR publishers are change-guarded (`FrameRouter`'s `state.heartRate != hr`, `BLEManager`'s
    /// standard-profile twin), so a steady heart rate banked ZERO points: the trace stalled and then
    /// lurched a whole burst of columns the moment the bpm moved, which is the "odd cadence" report. The
    /// x axis is sample INDEX, so banking the current reading once a second is what makes the comment
    /// above ("1 Hz and contiguous by construction") true rather than aspirational.
    ///
    /// `@State`, not a `let`: a `let` publisher is rebuilt every time Today re-renders this card, which
    /// resets the tick phase (the footgun `QuestCountdownView` documents). Held in state it is created
    /// once per view identity.
    @State private var sampleTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    private var liveRef: LiveState? { resolvedAppModel(appModelRef)?.live }
    /// Both replay their current value on subscription, which seeds the mirrors on appear.
    private var connectedPublisher: AnyPublisher<Bool, Never> {
        guard let live = liveRef else { return Empty().eraseToAnyPublisher() }
        return live.$connected.removeDuplicates().eraseToAnyPublisher()
    }
    private var heartRatePublisher: AnyPublisher<Int?, Never> {
        guard let live = liveRef else { return Empty().eraseToAnyPublisher() }
        return live.$heartRate.removeDuplicates().eraseToAnyPublisher()
    }

    private var isLive: Bool { connected && samples.count >= 2 }
    private var series: [Double] { isLive ? samples : fallback }
    private var bigBpm: Int? {
        if let hr = heartRate, hr > 0, connected { return hr }
        if let last = fallback.last { return Int(last.rounded()) }
        return nil
    }
    private var subtitle: String {
        if isLive { return String(localized: "Live · beat by beat") }
        if fallback.count >= 2 { return String(localized: "5-minute average · since midnight") }
        return connected ? String(localized: "Waiting for the strap") : String(localized: "Strap not connected")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: NoopMetrics.space2) {
                HStack(spacing: NoopMetrics.space1) {
                    Text("BEATS PER MINUTE")
                        .font(StrandFont.overline)
                        .tracking(1.6)
                        .foregroundStyle(StrandPalette.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(tint)
                        .fixedSize()
                        .accessibilityHidden(true)
                }
                .layoutPriority(1)
                Spacer(minLength: NoopMetrics.space2)
                if isLive {
                    // Reuses the existing incoming-HR event pulse; no timer or continuous redraw loop.
                    Image(systemName: "heart.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tint)
                        .scaleEffect(beat ? 1.18 : 0.88)
                        .opacity(beat ? 1 : 0.62)
                        .animation(.easeOut(duration: 0.28), value: beat)
                        .accessibilityHidden(true)
                }
                if let hr = bigBpm {
                    (Text("\(hr)").font(StrandFont.rounded(22)).monospacedDigit()
                        + Text(" bpm").font(StrandFont.caption))
                        .foregroundStyle(tint)
                        .contentTransition(.numericText())
                        .animation(.easeOut(duration: 0.25), value: hr)
                }
            }
            Text(subtitle)
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.textTertiary)
            if series.count >= 2 {
                ZStack {
                    LiquidHeartRateGrid()
                    LiquidThread(bpm: series,
                                 segments: isLive ? nil : (fallbackSegments.count == series.count
                                                           ? fallbackSegments : nil),
                                 tint: tint, height: 92, animated: animated)
                }
                .frame(height: 92)
                .clipShape(RoundedRectangle(cornerRadius: NoopMetrics.space2, style: .continuous))
                HStack {
                    stat(String(localized: "Min"), series.min())
                    Spacer()
                    stat(String(localized: "Avg"), series.reduce(0, +) / Double(series.count))
                    Spacer()
                    stat(String(localized: "Max"), series.max())
                }
            } else {
                Text(connected
                     ? String(localized: "Waiting for a live heartbeat…")
                     : String(localized: "Connect your strap to see live heart rate"))
                    .font(StrandFont.caption)
                    .foregroundStyle(StrandPalette.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 24)
            }
        }
        // Seed on appear so the card never waits for the next event to show a shape.
        .onAppear {
            visible = true
            // Away long enough to have missed samples: start the trace again rather than splice the two
            // stretches together as though the time between them had been recorded (the x axis is sample
            // index, so a splice would draw a continuous line across the gap, #2082).
            if let hiddenAt, Date().timeIntervalSince(hiddenAt) > 2 { samples = [] }
            hiddenAt = nil
            // Read straight off the store: the mirrors below may not have received their replay yet.
            if let live = liveRef {
                connected = live.connected
                heartRate = live.heartRate
            }
            if samples.isEmpty, let hr = heartRate, hr > 0 { samples = [Double(hr)] }
        }
        .onDisappear {
            visible = false
            hiddenAt = Date()
        }
        // Mirrored only while on screen; `onAppear` re-reads both, so nothing is missed on the way back.
        .onReceive(connectedPublisher) { value in
            if visible, connected != value { connected = value }
        }
        .onReceive(heartRatePublisher) { value in
            if visible, heartRate != value { heartRate = value }
        }
        // ONE appender, on the clock. A genuine bpm change still reaches the big number instantly (it
        // reads `live.heartRate` directly); the trace picks it up on the next tick, ≤ 1 s and one column
        // away, and a held reading now advances the line instead of freezing it.
        .onReceive(sampleTimer) { _ in bankLiveSample() }
        // A dropped link must not leave the last trace on screen as though it were still streaming.
        .onChangeCompat(of: connected) { isConnected in if !isConnected { samples = [] } }
    }

    /// Bank the reading the strap is currently holding. Invents nothing: it is the same value every other
    /// surface reads straight off `live.heartRate`, re-sampled because the publisher only fires on change.
    private func bankLiveSample() {
        guard visible, connected, let hr = heartRate, hr > 0 else { return }
        samples.append(Double(hr))
        if samples.count > maxSamples { samples.removeFirst(samples.count - maxSamples) }
        beat.toggle()
    }

    private func stat(_ label: String, _ v: Double?) -> some View {
        HStack(spacing: 5) {
            Text(label).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
            Text(v.map { String(Int($0.rounded())) } ?? TelosType.absent)
                .font(StrandFont.captionNumber).foregroundStyle(StrandPalette.textSecondary)
        }
    }
}

/// Static technical grid behind the live trace. Canvas draws only when layout/style changes, so the
/// incoming heart-rate samples remain the card's sole animation driver.
private struct LiquidHeartRateGrid: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            let columns = 8
            let rows = 4

            for column in 1..<columns {
                let x = size.width * CGFloat(column) / CGFloat(columns)
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            for row in 1..<rows {
                let y = size.height * CGFloat(row) / CGFloat(rows)
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }

            context.stroke(path,
                           with: .color(StrandPalette.hairline.opacity(0.34)),
                           lineWidth: 0.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension LiquidTodayView {
    /// The summary card's history-derived values, built once per load() (see `cachedSummaryHistory`).
    /// `chargeDisplay` and `todayKey` are the inputs it was built for; the readers use it only when both
    /// still match, so a cache hit is always the same value the live computation would return.
    struct SummaryHistoryCache {
        let todayKey: String
        let chargeDisplay: ChargeDisplay
        let calibrationReason: String?
        let staleNights: Int?

        static func build(chargeDisplay: ChargeDisplay, days: [DailyMetric], todayKey: String) -> SummaryHistoryCache {
            let dayKeys = days.map(\.day)
            let nightlyHrv = days.map(\.avgHrv)
            return SummaryHistoryCache(
                todayKey: todayKey,
                chargeDisplay: chargeDisplay,
                calibrationReason: chargeDisplay.calibrationReason(dayKeys: dayKeys, nightlyHrv: nightlyHrv,
                                                                   today: todayKey),
                staleNights: Baselines.nightsSinceNewestValidNight(dayKeys: dayKeys, nightlyHrv: nightlyHrv,
                                                                   today: todayKey))
        }
    }

    /// What the strap-battery ring can honestly say, resolved from the three live signals it has.
    /// Pure + static so the truth table is testable with no strap (`LiquidBatteryDisplayTests`).
    ///
    /// The three signals are INDEPENDENT and land separately, which is the whole reason this exists:
    ///  • `connected` — the CoreBluetooth link.
    ///  • `batteryPct` — standard 0x2A19 (5/MG) or the GET_BATTERY_LEVEL response (4.0).
    ///  • `charging` — a different source entirely: the strap's BATTERY_LEVEL event (~every 8 min),
    ///    which keeps arriving live even mid-offload (`FrameRouter`, "flag only — battery % keeps its
    ///    family-specific source", #77).
    ///
    /// So "charging, but no % yet" is REACHABLE, not hypothetical. The old code nested the bolt inside
    /// `if let pct`, so that state rendered as `bolt.slash` — a crossed-out bolt at a wearer whose strap
    /// was on the charger, which reads as "battery dead". And it drew the ring on `batteryPct` alone with
    /// no `connected` gate: `LiveState.batteryPct` is never cleared (`clearBiometrics` deliberately leaves
    /// it), so a dead strap kept showing its last % as if live — a 21 h old reading rendered identically
    /// to a fresh one. Gating on `connected` here also makes this ring agree with `LiquidStrapBatteryRow`
    /// directly below it, which already required `live.connected`.
    /// The Effort hero's "no cardio load yet" honest note (#530 follow-up — Liquid parity with classic
    /// `TodayView.effortZeroNote`). Pure + static so the gate is testable with no view: the note shows
    /// ONLY for today when a strain value exists and is ~0 — a genuinely calm day reads near zero, while a
    /// no-data day shows its own ring overlay and a past day is never annotated. The caller passes
    /// `effortStrain(displayDay)` — the SAME resolved value the Effort hero draws (#1001) — so the note
    /// and the hero can never disagree about whether today is at zero.
    enum EffortDisplay {
        static func showsZeroNote(strain: Double?, isToday: Bool) -> Bool {
            guard isToday, let s = strain else { return false }
            return s < 1.0
        }
    }

    /// (A3/B2, docs/bugs/2026-07-15-strap-battery-backfill-observability.md)
    enum StrapBatteryDisplay: Equatable {
        /// No link — say nothing about charge. A stale % is worse than no %.
        case offline
        /// Linked, but no charge reading has landed yet. `charging` is still knowable on its own.
        case pending(charging: Bool)
        /// A reading from the current link.
        case charge(pct: Double, charging: Bool)
        /// The strap is not the active device, so this control has nothing to say and is not drawn.
        ///
        /// Distinct from [offline], which asserts a strap that IS active is not connected. Collapsing the
        /// two put a crossed-out bolt and "strap not connected" on the header of a wearer whose ring was
        /// streaming, which is a different false claim from the one #2208 is about rather than a fix for
        /// it, and the only one a ring-only wearer would see every day. (@pipiche38 on #2216)
        case notActiveDevice

        /// #2208: `activeIsWhoop` is required, not defaulted. `connected` alone was never enough: it is
        /// true the moment ANY source streams, `batteryPct` is the strap's and is never cleared, so under
        /// an active ring both halves of the old gate passed and this drew the strap's charge. Charging
        /// is strap-only for the same reason, so a non-WHOOP active device reports neither.
        ///
        /// No default value on purpose. A defaulted flag is one a future call site can forget, and
        /// forgetting it reinstates exactly this bug in a form that still compiles.
        static func resolve(activeIsWhoop: Bool, connected: Bool,
                            batteryPct: Double?, charging: Bool?) -> StrapBatteryDisplay {
            guard activeIsWhoop else { return .notActiveDevice }
            guard connected else { return .offline }
            guard let pct = batteryPct else { return .pending(charging: charging == true) }
            return .charge(pct: pct, charging: charging == true)
        }
    }

    /// What the Charge hero can honestly say for the selected day. Pure + static so the truth table is
    /// testable with no clock and no view (`LiquidChargeCarryTests`).
    ///
    /// See `LiquidChargeCarryTests` for the regression this closes: Liquid read `displayDay?.recovery`
    /// raw, so after the 04:00 rollover — or on any day with no scored night — Charge blanked while the
    /// Rest hero (`freshRestScore`) and the vitals (`Repository.lastVitalsDay`) carried right beside it,
    /// and the widget/watch/Live Activity (`Repository.widgetAnchor`, #911) all showed a number.
    ///
    /// The SELECTION is not re-implemented here: callers pass the row `TodayView.lastScoredRecoveryDay`
    /// picked (its #547 future-day guard included) and the caption comes from `TodayView.carriedCaption`,
    /// so the two Today screens cannot drift apart.
    enum ChargeDisplay: Equatable {
        /// The selected day scored its own Charge.
        case scored(pct: Double)
        /// No score for the selected day; showing a REAL prior night's, stamped with whose it is.
        case carried(pct: Double, caption: String)
        /// Pre-seed-gate: the baseline is still learning and owns its own "N of 4 nights" copy.
        case calibrating(nights: Int)
        /// Nothing honest to show — no score, no prior night, and not calibrating.
        case noData

        /// The number the hero vessel draws, or nil for the honest empty state. A carry draws the REAL
        /// prior value; the empty states draw nothing rather than a fabricated zero.
        var pct: Double? {
            switch self {
            case .scored(let p): return p
            case .carried(let p, _): return p
            case .calibrating, .noData: return nil
            }
        }

        /// The short Charge-state pill beside the greeting. It shares a row with the greeting under a
        /// `fixedSize`, so it stays SHORT — the carried day's full "Last night · <date>" stamp lives in
        /// `caption`, not here. Only `.calibrating` may say "Calibrating": the pill used to key off
        /// `recovery != nil` and so claimed a calibrating baseline on every unscored day, including a
        /// trusted wearer who simply hadn't worn the strap that night.
        var stateLabel: String {
            switch self {
            case .scored: return String(localized: "Solid")
            case .carried: return String(localized: "Last night")
            case .calibrating: return String(localized: "Calibrating")
            case .noData: return String(localized: "No data")
            }
        }

        /// The synthesis-card detail line while the baseline is still forming — the same "N of
        /// `Baselines.minNightsSeed` nights" progress classic `TodayView.calibrationDetail` surfaces, so a
        /// wearer in their first few nights reads identical calibration copy on both Today screens (before
        /// this, Liquid dropped the count and showed a bare "Calibrating"). Non-nil ONLY for `.calibrating`:
        /// the compact greeting pill stays short ("Calibrating") because it shares a `fixedSize` row with
        /// the greeting, so the count lives here in the card, exactly as classic keeps it out of its
        /// `ScoreStatePill`. Reuses classic's String Catalog key verbatim — one entry serves both screens.
        var calibrationDetail: String? {
            guard case .calibrating(let nights) = self else { return nil }
            return String(localized: "Learning your baseline, \(nights) of \(Baselines.minNightsSeed) nights.")
        }

        /// The reason half, when nights are arriving but most carry no HRV (see `TodayView`'s twin). Nil
        /// when every observed night counted, so a healthy calibration says nothing extra.
        func calibrationReason(dayKeys: [String], nightlyHrv: [Double?], today: String) -> String? {
            guard case .calibrating = self else { return nil }
            let cov = Baselines.recentHrvCoverage(dayKeys: dayKeys, nightlyHrv: nightlyHrv, today: today)
            guard cov.missing > 0, cov.observed > 0 else { return nil }
            return String(localized: "\(cov.missing) of the last \(cov.observed) nights recorded no HRV. Check the strap is worn overnight and syncing.")
        }

        static func resolve(todayRecovery: Double?, priorScored: DailyMetric?,
                            calibrationNights: Int?, todayKey: String) -> ChargeDisplay {
            if let pct = todayRecovery { return .scored(pct: pct) }
            // Calibration owns its own copy and beats the carry — mid-calibration there is no trustworthy
            // prior score to stand in. Mirrors `lastScoredRecoveryDay`, which returns nil when calibrating.
            if let n = calibrationNights { return .calibrating(nights: n) }
            // `lastScoredRecoveryDay` only ever selects a row whose recovery is non-nil, so the second bind
            // is belt-and-suspenders: a nil falls through to noData rather than fabricating a carry.
            guard let prior = priorScored, let pct = prior.recovery else { return .noData }
            return .carried(pct: pct,
                            caption: TodayView.carriedCaption(priorDayKey: prior.day, todayKey: todayKey))
        }
    }
}

/// Strap-battery ring. At sync start it briefly expands within the trailing control row, then settles into
/// an in-place spinner; the layered header keeps either state from moving the Today content. Tap → Devices.
private struct LiquidBatteryButton: View {
    @EnvironmentObject var live: LiveState
    @EnvironmentObject var router: NavRouter

    /// Debounced by `debouncedSyncSignal` below, so a per-chunk `backfilling` gap cannot flash the
    /// indicator back to the battery reading in the middle of one logical sync.
    @State private var syncing = false
    #if DEBUG
    /// Driven only by the `--demo-sync` harness; ignored entirely when that flag is absent.
    @State private var demoSyncing = false
    /// Synthetic chunk tally for the harness, so the expanded read-out is exercised without a strap.
    /// Kept local rather than written into LiveState — a demo aid must not touch real collector state.
    @State private var demoChunks = 0
    #endif

    /// The raw, confirmed "strap history is syncing" signal.
    ///
    /// Pull-to-refresh is not evidence of an offload: `syncNow()` can still decline after its
    /// connected/bonded gate when the connection handshake or backing store is not ready. A successful
    /// `beginBackfill()` publishes `live.backfilling` synchronously, so that state is both prompt and the
    /// only honest source for the header and its VoiceOver label.
    private var syncingRaw: Bool {
        #if DEBUG
        if DemoSyncHarness.active { return demoSyncing }
        #endif
        return live.backfilling
    }

    private var batteryDisplay: LiquidTodayView.StrapBatteryDisplay {
        #if DEBUG
        if DemoSyncHarness.active {
            // The harness stands in for a connected WHOOP, so it answers this the way one would.
            return .resolve(
                activeIsWhoop: true,
                connected: true,
                batteryPct: DemoSyncHarness.batteryPercent,
                charging: DemoSyncHarness.charging
            )
        }
        #endif
        return .resolve(
            activeIsWhoop: live.activeIsWhoop,
            connected: live.connected,
            batteryPct: live.batteryPct,
            charging: live.charging
        )
    }

    private var indicatorState: ChargeSyncIndicator.BatteryState {
        switch batteryDisplay {
        case .offline, .notActiveDevice:
            return .offline
        case .pending(let charging):
            return .pending(charging: charging)
        case .charge(let percent, let charging):
            return .charge(percent: percent, charging: charging)
        }
    }

    var body: some View {
        // Not drawn at all when the strap is not the active device. The alternative is a glyph that
        // has to say SOMETHING about a strap nobody is wearing, and every option is a claim: a charge
        // that is not the active device's, or a crossed-out bolt asserting a disconnection that is not
        // the interesting fact. The two Today rows already resolve it this way. (#2208)
        if case .notActiveDevice = batteryDisplay {
            EmptyView()
        } else {
            Button { router.openDevices() } label: {
                ChargeSyncIndicator(
                    batteryState: indicatorState,
                    syncing: syncing,
                    chunks: syncChunks
                )
            }
            .nativeLiquidGlassSyncButton()
            .accessibilityLabel(batteryAccessibility)
            .debouncedSyncSignal(syncingRaw, into: $syncing)
            // DEBUG-gated at the CALL SITE too, not just in the body: in Release the harness must cost
            // literally nothing, rather than an async task created and immediately returned per appearance.
            #if DEBUG
            .task { await runDemoSyncCycleIfNeeded() }
            #endif
        }
    }

    /// DEBUG `--demo-sync` only: loop the syncing signal so the charge→sync morph plays in both
    /// directions without a strap. Returns immediately in Release and whenever the flag is absent, and
    /// `.task` cancels it on disappear.
    private func runDemoSyncCycleIfNeeded() async {
        #if DEBUG
        guard DemoSyncHarness.active else { return }
        while !Task.isCancelled {
            try? await Task.sleep(
                nanoseconds: UInt64(DemoSyncHarness.idleSeconds * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            demoChunks = 0
            demoSyncing = true
            // Tick the tally the way an offload does, so the expanded label is watched changing rather
            // than appearing once and holding.
            for tick in 1...DemoSyncHarness.chunkTicks {
                try? await Task.sleep(
                    nanoseconds: UInt64(DemoSyncHarness.chunkIntervalSeconds * 1_000_000_000)
                )
                guard !Task.isCancelled else { return }
                demoChunks = tick
            }
            demoSyncing = false
        }
        #endif
    }

    /// Chunks acked this session, shown inside the spinner where the battery percentage sits. The
    /// expanded label stays "Syncing" — this is the numeric read-out, not the caption.
    private var syncChunks: Int {
        #if DEBUG
        if DemoSyncHarness.active { return demoChunks }
        #endif
        return live.syncChunksThisSession
    }

    /// Never "Strap battery" alone for a no-reading state — that was indistinguishable from a real one.
    private var batteryAccessibility: String {
        if syncing {
            // `syncChunks` is a COUNT, not an index, so it reads "3 chunks" — the phrasing the Android
            // twin and `SyncStatusChip` already use. Reusing that exact key also means this read-out
            // inherits its existing translations rather than adding an untranslated variant.
            //
            // The SAME accessor the ring draws from, not `live.syncChunksThisSession` directly: in
            // Release the two are identical, but under `--demo-sync` reading LiveState here would have
            // VoiceOver announcing a real count while the ring showed the synthetic one — i.e. the
            // harness could not be used to check the read-out it exists to exercise.
            let n = syncChunks
            guard n > 0 else { return String(localized: "Syncing strap history") }
            // #689/#815: the connect-time ring backlog, when the strap reported one. Zero is dropped by
            // `SyncChipState.resolve`, and dropped here for the same reason: "0 pages behind" beside a
            // running sync contradicts itself. Both counts inflect — the phrase is built from its own
            // entry and joined through a template, so "1 chunk" and "1 page" read correctly and the
            // joining punctuation stays inside the translated template rather than being concatenated.
            let behind = live.pagesBehindAtConnect
                .flatMap { $0 > 0 ? $0 : nil }
                .map { String(localized: "\($0) pages behind at connect") }
            if let behind {
                return String(localized: "Syncing strap history, \(n) chunks, \(behind)")
            }
            return String(localized: "Syncing strap history, \(n) chunks")
        }

        switch batteryDisplay {
        case .notActiveDevice:
            return ""          // not drawn; the label is unreachable and must not claim anything
        case .offline:
            return String(localized: "Strap battery, strap not connected")
        case .pending(let charging):
            return charging
                ? String(localized: "Strap battery charging, no reading yet")
                : String(localized: "Strap battery, no reading yet")
        case .charge(let percent, let charging):
            let n = Int(percent.rounded())
            return charging
                ? String(localized: "Strap battery \(n) percent, charging")
                : String(localized: "Strap battery \(n) percent")
        }
    }
}

private extension View {
    /// The edge-to-edge photo is overlaid after the native button style so it can fill the face. Finish
    /// the composed control with interactive system glass as the topmost visual layer; otherwise the
    /// opaque photo would conceal the button style's refraction and highlight. macOS keeps the photo
    /// as-is (Liquid Glass is iOS-only).
    @ViewBuilder
    func nativeLiquidGlassPhotoFinish() -> some View {
        self.nativeLiquidGlassCircleFinish()
    }

    /// Platform-owned Home-header button chrome. iOS 26 supplies the interactive Liquid Glass button
    /// material; macOS and older iOS keep the same circular geometry with a native system material.
    @ViewBuilder
    func nativeLiquidGlassHeaderButton() -> some View {
        self.nativeLiquidGlassButtonChrome(controlSize: .small) {
            self
                .buttonStyle(LiquidPressStyle())
                // §2.1 rule 2: no material over scrolling content — the one solid glass fallback.
                .nativeLiquidGlassFallbackSurface(Circle())
        }
    }

    /// Exact-bounds glass for the charge-to-sync morph. The same Capsule stretches only while its label
    /// expands. Not `nativeLiquidGlassButtonChrome(capsule:)`: `.buttonBorderShape(.capsule)` applies the
    /// system's capsule metrics, which pad wider than tall and render the compact 36-point state as a
    /// pill — hence the manual, equal padding here, which keeps it circular.
    ///
    /// iOS 26 matches the sibling `.glass` circles, whose own `.small` chrome insets the label by the
    /// same amount. The fallbacks add no padding: their siblings draw the material straight onto a
    /// 36-point label, so a Capsule over the identical 36×36 frame is already that circle.
    @ViewBuilder
    func nativeLiquidGlassSyncButton() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self
                .buttonStyle(.plain)
                .padding(NoopMetrics.syncIndicatorGlassPadding)
                .glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self
                .buttonStyle(LiquidPressStyle())
                .nativeLiquidGlassFallbackSurface(Capsule())
        }
        #else
        self
            .buttonStyle(LiquidPressStyle())
            .nativeLiquidGlassFallbackSurface(Capsule())
        #endif
    }
}

/// Strap-history sync state inside the Data Sources card. Owns LiveState; display-only.
///
/// B1 (docs/bugs/2026-07-15-strap-battery-backfill-observability.md): the v8 Liquid redesign shipped no
/// backfill indication AT ALL, so on the iOS default Today a multi-hour history recovery was completely
/// invisible — the wearer could not tell a working strap mid-drain from a dead one. The classic
/// `TodayView` has always had this (`SyncStatusChip`), as do the Mac Sleep/Intelligence screens and the
/// menu bar (`SyncingHistoryNote`); Liquid simply dropped it. Same class of regression as #992, which
/// dropped the "~X days left" runtime estimate from the row directly above this one.
///
/// Deliberately scoped to what LiveState can honestly answer: THAT a drain is running, how many chunks
/// it has pulled, and when one last completed. It does NOT yet say "~15h behind" — that needs the
/// persisted data frontier (max HR ts) compared against `strapRange.newestUnix`, and the frontier is a
/// Repository read that LiveState does not carry. That remains open in B1. Kept here in the Data Sources
/// card as the detailed view; `LiquidBatteryButton` above is the header's ambient at-a-glance signal.
private struct LiquidSyncStatusRow: View {
    @EnvironmentObject var live: LiveState
    var body: some View {
        // #2213 FIRST, because it is the cause of everything else this row can say. A strap that refuses
        // NOOP's writes never completes the connect handshake, so the history offload is never unblocked —
        // and liquid Today is the DEFAULT Today on both platforms while being the one surface that rendered
        // neither `pairingHint` nor `lastSyncError`. A reported 5/MG owner therefore had no screen anywhere
        // naming why their steps and nights were missing; this row simply stayed absent.
        if live.strapWritesRefused {
            pairingRow
        } else if live.backfilling {
            row(String(localized: "Strap history"), value: chunks, tone: StrandPalette.accent)
        } else if let err = live.lastSyncError {
            // …and the ordinary stalled-offload error, which classic Today has always shown here and this
            // row silently dropped in the liquid rewrite.
            row(String(localized: "Strap history"), value: err, tone: StrandPalette.statusWarning)
        } else if let ts = live.lastSyncedAt {
            row(String(localized: "Strap history"),
                value: String(localized: "Synced \(relativeAgo(ts))"), tone: StrandPalette.textPrimary)
        }
    }

    /// The unpaired-strap row. Stacked rather than trailing-aligned like the others: this is two sentences of
    /// guidance the user has to act on, not a status word, and squeezing it into the value column would clip
    /// it. `verbatim` because the text is the BLE layer's own (#78 / #2213), not a second copy authored here.
    @ViewBuilder
    private var pairingRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Strap history").font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                Spacer()
                Text("Not paired").font(StrandFont.subhead).foregroundStyle(StrandPalette.statusWarning)
            }
            Text(verbatim: live.pairingHint ?? BondRefusalGiveUp.writesRefusedHint())
                .font(StrandFont.caption)
                .foregroundStyle(StrandPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    /// "Syncing…" alone reads as a spinner that might be stuck; the chunk count is the cheapest available
    /// proof that the drain is actually moving. Suppressed at zero — a session that has pulled nothing yet
    /// should not claim "0 chunks pulled" as if that were progress.
    private var chunks: String {
        live.syncChunksThisSession > 0
            ? String(localized: "Syncing… \(live.syncChunksThisSession) chunks")
            : String(localized: "Syncing…")
    }

    private func row(_ label: String, value: String, tone: Color) -> some View {
        HStack(alignment: .top) {
            Text(label).font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
            Spacer()
            // Wraps rather than truncates: the sync ERROR now comes through here (classic Today has always
            // shown it, this row dropped it in the liquid rewrite) and those sentences are far longer than
            // the "Synced 4m ago" this column was sized for. `verbatim` because `value` is already a resolved
            // String — the localizable callers do their own `String(localized:)`, and a `Text(String)`
            // initializer would re-interpret an error message as a localization key.
            Text(verbatim: value)
                .font(StrandFont.subhead).foregroundStyle(tone)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The strap-battery readout inside the Data Sources card. Owns LiveState; display-only.
private struct LiquidStrapBatteryRow: View {
    @EnvironmentObject var live: LiveState
    var body: some View {
        // #2208: the strap's charge only when the strap is the active device.
        if live.connected, live.activeIsWhoop, let pct = live.batteryPct {
            HStack {
                Text("Strap battery").font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                Spacer()
                // #972: append "· Charging"; #992: append the "~X days left" runtime the v8 redesign dropped.
                Text(batteryText(pct: pct))
                    .font(StrandFont.number(15)).foregroundStyle(StrandPalette.textPrimary)
            }
        }
    }

    /// "87%" plus a trailing "· Charging" (#972) or "· ~9 days left" runtime (#992), matching the Settings /
    /// Mac / Android pill and the classic Today badge.
    private func batteryText(pct: Double) -> String {
        let base = "\(Int(pct.rounded()))%"
        if live.charging == true { return "\(base) · \(String(localized: "Charging"))" }
        if let est = estimateText { return "\(base) · \(est)" }
        return base
    }

    /// #992: the v8 Liquid redesign dropped the "~X days left" estimate the classic Today showed (#713).
    /// Reproduced verbatim from `TodayView.estimateText`: under 48 h show hours, at two days or more round to
    /// days; nil (no banked discharge yet, or charging) hides it, so the row only ever shows an estimate we trust.
    private var estimateText: String? {
        guard live.charging != true, let est = live.batteryEstimate else { return nil }
        let hours = est.hoursRemaining
        guard hours.isFinite, hours > 0 else { return nil }
        if hours < 48 {
            return String(localized: "~\(Int(hours.rounded()))h left")
        }
        let days = Int((hours / 24).rounded())
        return days == 1
            ? String(localized: "~1 day left")
            : String(localized: "~\(days) days left")
    }
}

// MARK: - Cross-platform chrome helpers
//
// The liquid Today is shared with the macOS target now (the mac split-view shell hosts it too). A few of
// its chrome modifiers are iOS-only, so they are wrapped here: `topBarTrailing` + `navigationBarTitleDisplayMode`
// don't exist on macOS, and `presentationCompactAdaptation` is an iOS phone-width concern. These keep the
// exact iOS behaviour while giving macOS the platform-correct equivalent.
private extension View {
    /// A sheet's trailing "Done" button (inline title on iOS; the confirmation-action toolbar slot on macOS).
    @ViewBuilder func liquidSheetDoneChrome(done: @escaping () -> Void) -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: done).foregroundStyle(StrandPalette.accent)
                }
            }
        #else
        self.toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", action: done).foregroundStyle(StrandPalette.accent)
            }
        }
        #endif
    }

    /// Keep a popover a popover in compact width (iOS 16.4+); a no-op on macOS where popovers never adapt.
    @ViewBuilder func liquidPopoverAdaptation() -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) { self.presentationCompactAdaptation(.popover) } else { self }
        #else
        self
        #endif
    }

    /// Present the Live Session screen: fullScreenCover on iOS (the guardian owns the display mid-
    /// workout), a plain sheet on macOS where fullScreenCover doesn't exist. The session view calls
    /// `onClose` itself once the summary is dismissed.
    @ViewBuilder func liveSessionCover(isPresented: Binding<Bool>) -> some View {
        #if os(iOS)
        self.fullScreenCover(isPresented: isPresented) {
            LiveSessionView(onClose: { isPresented.wrappedValue = false })
        }
        #else
        self.sheet(isPresented: isPresented) {
            LiveSessionView(onClose: { isPresented.wrappedValue = false })
        }
        #endif
    }
}

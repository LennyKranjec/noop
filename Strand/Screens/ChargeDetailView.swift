import SwiftUI
import Charts
import StrandDesign
import StrandAnalytics
import WhoopStore

// ChargeDetailView.swift — the Charge ring, opened up (Home → tap Charge).
//
// Three parts, top to bottom:
//   1. TODAY'S CHARGE. The hero's own resolved figure, carried in the route (`ChargeHeroFigure`), so this
//      screen can never show a different number from the ring that was tapped. Source label and confidence
//      tier are the hero's, verbatim.
//   2. WHAT DROVE IT. One row per input of the Charge model: the night's value against the personal
//      baseline it was scored against (the same point-in-time folds and epochs as `ChargeBreakdownWiring`),
//      an arrow coloured by what is good for Charge (lower resting HR is better), and the engine's signed
//      points where the term fed the score. A missing input is "—" with the reason, never 0. A tap on a row
//      unfolds that metric's own history under it.
//   3. HOW IT HAS RUN. Charge, HRV, resting HR and (when measured) respiratory rate over 7 / 30 / 90 days.
//      Each chart scrubs with a finger (a rule plus a callout with the day and the value); the personal
//      baseline is dashed. A night with no reading is a gap in the line, not a slope across it.
//
// COST: one read of `Repository.chargeHistoryDays()` per refresh. The folds and the mapping run off the main actor
// (`runUnescalated`) and land in one assignment.

// MARK: - The hero's figure (the route's payload)

/// Where the hero's Charge came from, as the hero resolved it.
enum ChargeFigureOrigin: Hashable, Sendable {
    /// The app's own score for the day.
    case own
    /// WHOOP's own recovery for the day.
    case whoop
    /// A stored daily figure (merged or imported) when neither of the above exists.
    case stored
    /// No figure.
    case absent
}

/// The Charge ring's figure exactly as the hero drew it.
struct ChargeHeroFigure: Hashable, Sendable {
    let value: Double?
    let sourceLabel: String?
    let confidence: TelosConfidence
    let origin: ChargeFigureOrigin
    let isCarried: Bool
    /// The display date of a carried figure (the hero's footer), nil when not carried.
    let carriedFrom: String?
    /// The day the figure belongs to ("yyyy-MM-dd"); the driver rows read this day's night.
    let dayKey: String
    /// The app's own Rest for that night (0–100): the sleep term the Charge model scores.
    let restPercent: Double?

    static func == (lhs: ChargeHeroFigure, rhs: ChargeHeroFigure) -> Bool {
        lhs.value == rhs.value && lhs.sourceLabel == rhs.sourceLabel && lhs.confidence == rhs.confidence
            && lhs.origin == rhs.origin && lhs.isCarried == rhs.isCarried && lhs.carriedFrom == rhs.carriedFrom
            && lhs.dayKey == rhs.dayKey && lhs.restPercent == rhs.restPercent
    }

    /// `TelosConfidence` is not Hashable; equal figures still hash equally without it.
    func hash(into hasher: inout Hasher) {
        hasher.combine(dayKey)
        hasher.combine(value)
        hasher.combine(origin)
        hasher.combine(sourceLabel)
    }
}

// MARK: - The model (built off the main actor)

/// One driver row: the night's value, the reference it is judged against, the engine's points.
struct ChargeDriverLine: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable {
        case hrv, restingHr, resp, skinTemp, rest, spo2
    }

    /// What the reference is, so the caption names it honestly.
    enum BaselineKind: Sendable {
        /// A learned personal baseline (the Charge model's own fold).
        case personal
        /// A fixed reference, not learned (Rest's "good night" centre).
        case reference
        /// Zero deviation from the personal normal (skin temperature is stored as a deviation).
        case yourNormal
        /// A plain average of earlier nights (SpO2 has no learned baseline).
        case average
    }

    let kind: Kind
    let value: Double?
    let baseline: Double?
    let baselineKind: BaselineKind
    /// Why `value` is missing. Shown only when it is.
    let missingReason: String?
    /// Why `baseline` is missing while the value is there.
    let baselineReason: String?
    /// The engine's signed contribution to Charge in points; nil when the term did not feed the score.
    let points: Int?

    var id: String { kind.rawValue }
}

/// One plotted day.
struct ChargeChartPoint: Identifiable, Sendable, Equatable {
    let day: String
    let date: Date
    let value: Double
    /// Bumped at every gap, so the line breaks instead of bridging a missing night.
    let segment: Int

    var id: String { day }
}

/// A metric's daily values and its point-in-time baseline over the window.
struct ChargeSeries: Sendable, Equatable {
    var points: [ChargeChartPoint]
    var baseline: [ChargeChartPoint]

    static let empty = ChargeSeries(points: [], baseline: [])
}

struct ChargeDetailModel: Sendable {
    let lines: [ChargeDriverLine]
    let charge: ChargeSeries
    let hrv: ChargeSeries
    let restingHr: ChargeSeries
    let resp: ChargeSeries
    let skinTemp: ChargeSeries
    let rest: ChargeSeries
    let spo2: ChargeSeries

    func series(_ kind: ChargeDriverLine.Kind) -> ChargeSeries {
        switch kind {
        case .hrv: return hrv
        case .restingHr: return restingHr
        case .resp: return resp
        case .skinTemp: return skinTemp
        case .rest: return rest
        case .spo2: return spo2
        }
    }
}

/// `DailyMetric` is not declared Sendable; the array is read-only once boxed.
struct ChargeDaysBox: @unchecked Sendable {
    let days: [DailyMetric]
}

/// Pure: no store, no SwiftUI state. Nonisolated, so it runs inside `runUnescalated`.
enum ChargeDetailBuilder {
    /// The longest range offered.
    static let windowDays = 90

    /// `restByDay` is the stored Rest history (Rest has no column of its own in the day rows).
    static func build(days input: [DailyMetric], dayKey: String, restPercent: Double?,
                      restByDay: [String: Double] = [:]) -> ChargeDetailModel {
        // Folds need ascending keys; a merged `repo.days` is not guaranteed sorted.
        let days = input.sorted { $0.day < $1.day }
        let row = days.last(where: { $0.day == dayKey })
        // The same epochs the headline honours (see `ChargeBreakdownWiring.breakdown`).
        let hrvCut = Baselines.hrvBaselineEpoch()
        let recoveryCut = Baselines.recoveryBaselineEpoch()
        let respCut = max(recoveryCut, UserDefaults.standard.double(forKey: ChargeBreakdownWiring.respEraEpochKey))

        let lines = driverLines(days: days, row: row, dayKey: dayKey, restPercent: restPercent,
                                hrvCut: hrvCut, recoveryCut: recoveryCut, respCut: respCut)

        let window = windowKeys(endingOn: dayKey, count: windowDays)
        guard !window.isEmpty else {
            return ChargeDetailModel(lines: lines, charge: .empty, hrv: .empty, restingHr: .empty, resp: .empty,
                                     skinTemp: .empty, rest: .empty, spo2: .empty)
        }
        let byDay = Dictionary(days.map { ($0.day, $0) }, uniquingKeysWith: { _, new in new })
        let keys = days.map(\.day)
        // Point-in-time baselines: each day against the nights before it, as the score was.
        let hrvAsOf = Baselines.foldHistoryAsOf(days.map(\.avgHrv), dayKeys: keys, cfg: Baselines.hrvCfg,
                                                baselineEpoch: hrvCut, asOf: window)
        let rhrAsOf = Baselines.foldHistoryAsOf(days.map { $0.restingHr.map(Double.init) }, dayKeys: keys,
                                                cfg: Baselines.restingHRCfg, baselineEpoch: recoveryCut, asOf: window)
        let respAsOf = Baselines.foldHistoryAsOf(days.map(\.respRateBpm), dayKeys: keys, cfg: Baselines.respCfg,
                                                 baselineEpoch: respCut, asOf: window)

        // The field holds either a deviation or an absolute °C; only the newest night's kind is one scale.
        let newestSkin = window.reversed().lazy.compactMap { byDay[$0]?.skinTempDevC }.first
        let skinIsAbsolute = newestSkin.map { VitalBands.isAbsoluteSkinTemp($0) } ?? false
        // The row above shows the hero's own Rest for this day; the line ends on the same figure.
        var rest = restByDay
        if let restPercent { rest[dayKey] = restPercent }

        return ChargeDetailModel(
            lines: lines,
            charge: series(window, byDay, baselines: nil) { $0.recovery },
            hrv: series(window, byDay, baselines: hrvAsOf) { $0.avgHrv },
            restingHr: series(window, byDay, baselines: rhrAsOf) { $0.restingHr.map(Double.init) },
            resp: series(window, byDay, baselines: respAsOf) { $0.respRateBpm },
            skinTemp: series(window, byDay, baselines: nil) { row in
                row.skinTempDevC.flatMap { VitalBands.isAbsoluteSkinTemp($0) == skinIsAbsolute ? $0 : nil }
            },
            rest: series(window, baselines: nil) { rest[$0] },
            spo2: series(window, byDay, baselines: nil) { $0.spo2Pct })
    }

    // MARK: Driver rows

    private static func driverLines(days: [DailyMetric], row: DailyMetric?, dayKey: String, restPercent: Double?,
                                    hrvCut: Double, recoveryCut: Double, respCut: Double) -> [ChargeDriverLine] {
        // Only nights BEFORE this day, exactly as the headline's baseline (F3).
        let history = days.filter { $0.day < dayKey }
        let keys = history.map(\.day)
        func fold(_ values: [Double?], _ cfg: MetricCfg, _ epoch: Double) -> BaselineState {
            Baselines.foldHistoryAsOf(values, dayKeys: keys, cfg: cfg, baselineEpoch: epoch, asOf: [dayKey])[dayKey]
                ?? Baselines.foldHistory(values, cfg: cfg)
        }
        func forming(_ b: BaselineState) -> String {
            String(localized: "Baseline still forming (\(min(b.nValid, Baselines.minNightsSeed)) of \(Baselines.minNightsSeed) nights)")
        }
        let hrvBase = fold(history.map(\.avgHrv), Baselines.hrvCfg, hrvCut)
        let rhrBase = fold(history.map { $0.restingHr.map(Double.init) }, Baselines.restingHRCfg, recoveryCut)
        let respBase = fold(history.map(\.respRateBpm), Baselines.respCfg, respCut)

        // The engine's signed points, keyed by its term labels (ChargeDrivers.swift).
        var points: [String: Int] = [:]
        if let row, let breakdown = ChargeBreakdownWiring.breakdown(days: days, row: row,
                                                                     sleepPerfPercent: restPercent) {
            for d in breakdown.drivers { points[d.label] = d.deltaPoints }
        }

        let noNight = String(localized: "No night recorded for this day yet")
        func missing(_ value: Double?, _ reason: String) -> String? {
            if row == nil { return noNight }
            return value == nil ? reason : nil
        }

        // HRV
        let hrv = row?.avgHrv
        let hrvLine = ChargeDriverLine(
            kind: .hrv, value: hrv,
            baseline: hrvBase.usable ? hrvBase.baseline : nil, baselineKind: .personal,
            missingReason: missing(hrv, String(localized: "No HRV measured for this night")),
            baselineReason: hrvBase.usable ? nil : forming(hrvBase),
            points: points["Heart rate variability"])

        // Resting heart rate
        let rhr = row?.restingHr.map(Double.init)
        let rhrLine = ChargeDriverLine(
            kind: .restingHr, value: rhr,
            baseline: rhrBase.usable ? rhrBase.baseline : nil, baselineKind: .personal,
            missingReason: missing(rhr, String(localized: "No resting heart rate for this night")),
            baselineReason: rhrBase.usable ? nil : forming(rhrBase),
            points: points["Resting heart rate"])

        // Respiratory rate
        let resp = row?.respRateBpm
        let respLine = ChargeDriverLine(
            kind: .resp, value: resp,
            baseline: respBase.usable ? respBase.baseline : nil, baselineKind: .personal,
            missingReason: missing(resp, String(localized: "Not measured for this night")),
            baselineReason: respBase.usable ? nil : forming(respBase),
            points: points["Respiratory rate"])

        // Skin temperature. On-device rows store a deviation from the personal normal (reference 0); an
        // imported row may hold an absolute °C, compared only with earlier nights of the same kind.
        let skin = row?.skinTempDevC
        var skinBase: Double? = nil
        var skinBaseKind = ChargeDriverLine.BaselineKind.yourNormal
        var skinBaseReason: String? = nil
        if let s = skin {
            if VitalBands.isAbsoluteSkinTemp(s) {
                skinBaseKind = .personal
                if let cfg = Baselines.metricCfg["skin_temp"] {
                    let b = Baselines.foldHistory(
                        VitalBands.skinTempHistory(matching: s, in: history.map(\.skinTempDevC)), cfg: cfg)
                    if b.usable { skinBase = b.baseline } else { skinBaseReason = forming(b) }
                }
            } else {
                skinBase = 0
            }
        }
        let skinLine = ChargeDriverLine(
            kind: .skinTemp, value: skin, baseline: skinBase, baselineKind: skinBaseKind,
            missingReason: missing(skin, String(localized: "Not measured for this night")),
            baselineReason: skinBaseReason,
            points: points["Skin temperature"])

        // Rest: the model's sleep term is centred on a fixed "good night", not a learned baseline.
        let restLine = ChargeDriverLine(
            kind: .rest, value: restPercent,
            baseline: RecoveryScorer.sleepPerfCenter * 100, baselineKind: .reference,
            missingReason: restPercent == nil
                ? (row == nil ? noNight : String(localized: "No Rest score for this night"))
                : nil,
            baselineReason: nil,
            points: points["Sleep quality"])

        // SpO2: not a Charge input and no learned baseline, so a plain average of earlier readings.
        let spo2 = row?.spo2Pct
        let earlierSpo2 = history.suffix(30).compactMap(\.spo2Pct)
        let spo2Base: Double? = earlierSpo2.count >= Baselines.minNightsSeed
            ? earlierSpo2.reduce(0, +) / Double(earlierSpo2.count)
            : nil
        let spo2Line = ChargeDriverLine(
            kind: .spo2, value: spo2, baseline: spo2Base, baselineKind: .average,
            missingReason: missing(spo2, String(localized: "No SpO₂ reading for this night")),
            baselineReason: spo2Base == nil ? String(localized: "Too few earlier readings for an average") : nil,
            points: nil)

        return [hrvLine, rhrLine, respLine, skinLine, restLine, spo2Line]
    }

    // MARK: Series

    /// One metric over the window keys, with its baseline where usable. A missing night starts a new segment.
    private static func series(_ window: [String], _ byDay: [String: DailyMetric],
                               baselines: [String: BaselineState]?,
                               value: (DailyMetric) -> Double?) -> ChargeSeries {
        series(window, baselines: baselines) { key in byDay[key].flatMap(value) }
    }

    private static func series(_ window: [String], baselines: [String: BaselineState]?,
                               value: (String) -> Double?) -> ChargeSeries {
        var points: [ChargeChartPoint] = []
        var base: [ChargeChartPoint] = []
        var segment = 0
        var inRun = false
        var baseSegment = 0
        var inBaseRun = false
        for key in window {
            guard let date = localNoon(key) else { continue }
            if let v = value(key), v.isFinite {
                points.append(ChargeChartPoint(day: key, date: date, value: v, segment: segment))
                inRun = true
            } else if inRun {
                segment += 1
                inRun = false
            }
            if let b = baselines?[key], b.usable {
                base.append(ChargeChartPoint(day: key, date: date, value: b.baseline, segment: baseSegment))
                inBaseRun = true
            } else if inBaseRun {
                baseSegment += 1
                inBaseRun = false
            }
        }
        return ChargeSeries(points: points, baseline: base)
    }

    /// The `count` calendar day keys ending on `endKey`, oldest first. Empty for an unparseable key.
    static func windowKeys(endingOn endKey: String, count: Int) -> [String] {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        guard count > 0, let end = f.date(from: endKey) else { return [] }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return (0..<count).reversed().compactMap { back in
            cal.date(byAdding: .day, value: -back, to: end).map { f.string(from: $0) }
        }
    }

    /// Local noon of a "yyyy-MM-dd" key, so no DST shift moves a point onto a neighbouring day.
    static func localNoon(_ key: String) -> Date? {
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

// MARK: - Copy and formatting

enum ChargeDetailText {
    /// The app is running in German.
    static var isGerman: Bool { AppLanguage.activeLocale.identifier.hasPrefix("de") }

    private static let weekdaysDE = ["So", "Mo", "Di", "Mi", "Do", "Fr", "Sa"]
    private static let monthsDE = ["Jan", "Feb", "Mär", "Apr", "Mai", "Jun", "Jul", "Aug", "Sep", "Okt", "Nov", "Dez"]

    /// "Fr, 12. Dez" in German; the same short shape in any other app language.
    static func dayLabel(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.weekday, .day, .month], from: date)
        if isGerman, let wd = c.weekday, let d = c.day, let m = c.month, (1...7).contains(wd), (1...12).contains(m) {
            return "\(weekdaysDE[wd - 1]), \(d). \(monthsDE[m - 1])"
        }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).locale(AppLanguage.activeLocale))
    }

    static func decimal(_ v: Double, _ digits: Int) -> String {
        v.formatted(.number.precision(.fractionLength(digits)).locale(AppLanguage.activeLocale))
    }

    static func percent(_ v: Double) -> String { v.isFinite ? "\(Int(v.rounded()))%" : TelosType.absent }
}

/// The range chips.
enum ChargeDetailRange: Int, CaseIterable, Hashable {
    case week = 7
    case month = 30
    case quarter = 90

    /// "7T / 30T / 90T" in German, "7D / 30D / 90D" otherwise.
    var label: String { ChargeDetailText.isGerman ? "\(rawValue)T" : "\(rawValue)D" }
}

extension ChargeDriverLine.Kind {
    var title: String {
        switch self {
        case .hrv: return String(localized: "Heart rate variability")
        case .restingHr: return String(localized: "Resting heart rate")
        case .resp: return String(localized: "Respiratory rate")
        case .skinTemp: return String(localized: "Skin temperature")
        case .rest: return String(localized: "Rest")
        case .spo2: return String(localized: "Blood oxygen")
        }
    }

    var glyph: String {
        switch self {
        case .hrv: return "waveform.path.ecg"
        case .restingHr: return "heart.fill"
        case .resp: return "lungs.fill"
        case .skinTemp: return "thermometer.medium"
        case .rest: return "moon.stars.fill"
        case .spo2: return "drop.fill"
        }
    }

    var tint: Color {
        switch self {
        case .hrv: return TelosColor.charge
        case .restingHr: return TelosColor.heart
        case .resp: return TelosColor.lungs
        case .skinTemp: return TelosColor.amber
        case .rest: return TelosColor.rest
        case .spo2: return TelosColor.teal
        }
    }

    /// A move smaller than this reads as level (below the displayed precision).
    var levelTolerance: Double {
        switch self {
        case .hrv, .restingHr, .rest: return 0.5
        case .resp, .skinTemp: return 0.05
        case .spo2: return 0.25
        }
    }

    func format(_ v: Double) -> String {
        guard v.isFinite else { return TelosType.absent }
        switch self {
        case .hrv: return "\(Int(v.rounded())) ms"
        case .restingHr: return "\(Int(v.rounded())) bpm"
        case .resp: return "\(ChargeDetailText.decimal(v, 1)) /min"
        case .skinTemp:
            if VitalBands.isAbsoluteSkinTemp(v) { return "\(ChargeDetailText.decimal(v, 1)) °C" }
            let r = (v * 10).rounded() / 10
            let sign = r > 0 ? "+" : (r < 0 ? TelosType.minus : "±")
            return "\(sign)\(ChargeDetailText.decimal(abs(r), 1)) °C"
        case .rest: return ChargeDetailText.percent(v)
        case .spo2: return "\(ChargeDetailText.decimal(v, 1))%"
        }
    }
}

extension ChargeDriverLine {
    enum Trend { case up, down, level }

    var trend: Trend? {
        guard let v = value, let b = baseline else { return nil }
        let d = v - b
        if abs(d) < kind.levelTolerance { return .level }
        return d > 0 ? .up : .down
    }

    /// Whether the move is good for Charge: true good, false bad, nil neutral. HRV, Rest and SpO2: higher
    /// is better. Resting HR and respiratory rate: lower is better. Skin temperature: any drift past the
    /// typical band costs Charge (the model's symmetric penalty).
    var isFavourable: Bool? {
        guard let t = trend, t != .level, let v = value, let b = baseline else { return nil }
        switch kind {
        case .hrv, .rest, .spo2: return t == .up
        case .restingHr, .resp: return t == .down
        case .skinTemp: return abs(v - b) <= RecoveryScorer.skinTempTypicalBandC ? nil : false
        }
    }

    var trendColor: Color {
        switch isFavourable {
        case .some(true): return TelosColor.positive
        case .some(false): return TelosColor.critical
        case .none: return TelosColor.textTertiary
        }
    }

    /// The line under the value: the reference, or why there is none.
    var detail: String {
        if value == nil { return missingReason ?? String(localized: "Not measured for this night") }
        guard let b = baseline else { return baselineReason ?? String(localized: "No baseline yet") }
        let ref = kind.format(b)
        switch baselineKind {
        case .personal: return String(localized: "Your baseline \(ref)")
        case .reference: return String(localized: "Reference \(ref) (a good night)")
        case .yourNormal: return String(localized: "Your normal is \(ref)")
        case .average: return String(localized: "Average of earlier nights \(ref)")
        }
    }
}

// MARK: - The screen

struct ChargeDetailView: View {
    let figure: ChargeHeroFigure

    @EnvironmentObject private var repo: Repository
    @State private var model: ChargeDetailModel? = nil
    /// What the day's Charge is missing, read only when the ring is empty.
    @State private var gap: ChargeGap? = nil
    @State private var range: ChargeDetailRange = .month
    @State private var showGuide = false
    /// The driver row whose history is unfolded.
    @State private var openKind: ChargeDriverLine.Kind? = nil

    init(figure: ChargeHeroFigure) {
        self.figure = figure
    }

    var body: some View {
        ScreenScaffold(title: "Charge", subtitle: "What shaped it, and how it has run",
                       topBackground: liquidScaffoldSky()) {
            heroCard
            if let model {
                driversCard(model)
                trendsSection(model)
            } else {
                ComingSoon(what: "Reading your nights…")
            }
            guideLink
        }
        .reloadTask(id: repo.refreshSeq) { await load() }
        .sheet(isPresented: $showGuide) {
            NavigationStack { ScoringGuideView(initialSection: .charge, onClose: { showGuide = false }) }
        }
    }

    /// One read of the store's days; the folds and the mapping off the main actor; one assignment.
    @MainActor
    private func load() async {
        let box = ChargeDaysBox(days: await repo.chargeHistoryDays())
        let dayKey = figure.dayKey
        let rest = figure.restPercent
        // The window may end on an older day, so it is read from there back.
        let daysBack = ChargeDetailBuilder.localNoon(dayKey)
            .map { max(0, Int(Date().timeIntervalSince($0) / 86_400)) } ?? 0
        let restRows = await repo.exploreSeries(key: "sleep_performance", source: "my-whoop",
                                                days: ChargeDetailBuilder.windowDays + daysBack + 2)
        let restByDay = Dictionary(restRows.map { ($0.day, $0.value) }, uniquingKeysWith: { _, new in new })
        let built = await runUnescalated(priority: .userInitiated) {
            ChargeDetailBuilder.build(days: box.days, dayKey: dayKey, restPercent: rest, restByDay: restByDay)
        }
        model = built
        // Today only: the sentences speak of last night and of when the value comes.
        gap = figure.value == nil && dayKey == Repository.logicalDayKey(Date())
            ? await ChargeGapReader.read(dayKey: dayKey, repo: repo) : nil
    }

    // MARK: Today's Charge

    private var heroCard: some View {
        StrandCard(padding: TelosSpace.l, tint: TelosColor.charge) {
            HStack(alignment: .center, spacing: TelosSpace.l) {
                TelosRing(value: figure.value, color: TelosColor.charge, diameter: 112, unit: "%",
                          confidence: figure.confidence, isCarried: figure.isCarried,
                          accessibilityLabel: Text("Charge"))
                VStack(alignment: .leading, spacing: TelosSpace.xs) {
                    Text("Charge")
                        .font(TelosType.labelLarge)
                        .tracking(TelosType.Tracking.labelLarge)
                        .textCase(.uppercase)
                        .foregroundStyle(TelosColor.textPrimary)
                    Text(verbatim: originLine)
                        .font(TelosType.subhead)
                        .foregroundStyle(TelosColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let source = figure.sourceLabel {
                        Text(verbatim: source)
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textTertiary)
                    }
                    if !figure.confidence.isSolid {
                        ConfidenceTag(figure.confidence)
                    }
                    if let carried = figure.carriedFrom {
                        Text("Repeating \(carried) — nothing scored for today yet")
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var originLine: String {
        switch figure.origin {
        case .own: return String(localized: "Own score from the night's data")
        case .whoop: return String(localized: "WHOOP's score for this night")
        case .stored: return String(localized: "The stored score for this day")
        case .absent: return gap?.text ?? String(localized: "No Charge for this day yet")
        }
    }

    // MARK: Drivers

    private func driversCard(_ model: ChargeDetailModel) -> some View {
        StrandCard(padding: TelosSpace.l) {
            VStack(alignment: .leading, spacing: TelosSpace.m) {
                HStack(alignment: .firstTextBaseline) {
                    Text("What drove it")
                        .telosScale()
                        .textCase(.uppercase)
                        .foregroundStyle(TelosColor.textSecondary)
                    Spacer(minLength: TelosSpace.s)
                    if let day = ChargeDetailBuilder.localNoon(figure.dayKey) {
                        Text(verbatim: ChargeDetailText.dayLabel(day))
                            .font(TelosType.caption)
                            .foregroundStyle(TelosColor.textTertiary)
                    }
                }
                if figure.origin == .whoop {
                    Text("WHOOP weighs its own inputs. These rows are this app's readings of the same night.")
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(model.lines.enumerated()), id: \.element.id) { index, line in
                    if index > 0 {
                        Rectangle()
                            .fill(TelosColor.line)
                            .frame(height: TelosStroke.line)
                    }
                    driver(line, model)
                }
                Text("Arrows compare with your baseline; green helps Charge, red costs it. Points are what an input added to or took from Charge.")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// One driver, and under it, once tapped, the same metric over time.
    private func driver(_ line: ChargeDriverLine, _ model: ChargeDetailModel) -> some View {
        let isOpen = openKind == line.kind
        return VStack(alignment: .leading, spacing: TelosSpace.m) {
            Button {
                TelosHaptics.play(.select)
                withAnimation(TelosMotion.fade) { openKind = isOpen ? nil : line.kind }
            } label: {
                ChargeDriverLineRow(line: line, isOpen: isOpen)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Shows this metric over time"))
            if isOpen {
                let window = ChargeTrendWindow(endingOn: figure.dayKey, range: range)
                SegmentedPillControl(ChargeDetailRange.allCases, selection: $range) { $0.label }
                ChargeTrendCard(spec: .metric(line.kind, model, from: window.cutoff), xDomain: window.xDomain,
                                isFramed: false)
            }
        }
    }

    // MARK: Trends

    private func trendsSection(_ model: ChargeDetailModel) -> some View {
        let window = ChargeTrendWindow(endingOn: figure.dayKey, range: range)
        let xDomain = window.xDomain
        let cutoff = window.cutoff
        let chargePoints = model.charge.points.filter { $0.date >= cutoff }
        let chargeMean: Double? = chargePoints.count >= 2
            ? chargePoints.map(\.value).reduce(0, +) / Double(chargePoints.count)
            : nil
        let charge = ChargeTrendSpec(
            title: String(localized: "Charge"), tint: TelosColor.charge,
            points: chargePoints, baseline: [],
            flatBaseline: chargeMean, baselineName: String(localized: "Range average"), minSpan: 20,
            format: { ChargeDetailText.percent($0) })
        return VStack(alignment: .leading, spacing: TelosSpace.m) {
            Text("Over time")
                .telosScale()
                .textCase(.uppercase)
                .foregroundStyle(TelosColor.textSecondary)
            SegmentedPillControl(ChargeDetailRange.allCases, selection: $range) { $0.label }
            ChargeTrendCard(spec: charge, xDomain: xDomain)
            ChargeTrendCard(spec: .metric(.hrv, model, from: cutoff), xDomain: xDomain)
            ChargeTrendCard(spec: .metric(.restingHr, model, from: cutoff), xDomain: xDomain)
            // Respiratory rate only when the 90-day window holds any reading.
            if !model.resp.points.isEmpty {
                ChargeTrendCard(spec: .metric(.resp, model, from: cutoff), xDomain: xDomain)
            }
            Text("Touch and drag along a chart to read a day.")
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textTertiary)
        }
    }

    // MARK: Guide

    private var guideLink: some View {
        Button { showGuide = true } label: {
            HStack(spacing: TelosSpace.s) {
                Image(systemName: "info.circle")
                    .font(TelosType.glyphRow)
                    .accessibilityHidden(true)
                Text("How Charge is scored")
                    .font(TelosType.subhead.weight(.semibold))
                Spacer(minLength: TelosSpace.s)
                Image(systemName: "chevron.right")
                    .font(TelosType.glyphChevron)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(TelosColor.textPrimary)
            .padding(.horizontal, TelosSpace.l)
            .frame(maxWidth: .infinity, minHeight: TelosSpace.hitTarget)
            .frostedCardSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - A driver row

private struct ChargeDriverLineRow: View {
    let line: ChargeDriverLine
    let isOpen: Bool

    var body: some View {
        HStack(alignment: .top, spacing: TelosSpace.m) {
            Image(systemName: line.kind.glyph)
                .font(TelosType.glyphRow)
                .foregroundStyle(line.kind.tint)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
                    Text(verbatim: line.kind.title)
                        .font(TelosType.subhead.weight(.semibold))
                        .foregroundStyle(TelosColor.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: TelosSpace.s)
                    if let trend = line.trend {
                        Image(systemName: Self.glyph(trend))
                            .font(TelosType.glyphDelta)
                            .foregroundStyle(line.trendColor)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: line.value.map { line.kind.format($0) } ?? TelosType.absent)
                        .font(TelosType.numeralXS)
                        .foregroundStyle(line.value == nil ? TelosColor.textTertiary : TelosColor.textPrimary)
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down")
                        .font(TelosType.glyphDelta)
                        .foregroundStyle(TelosColor.textTertiary)
                        .accessibilityHidden(true)
                }
                HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
                    Text(verbatim: line.detail)
                        .font(TelosType.footnote)
                        .foregroundStyle(TelosColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: TelosSpace.s)
                    if let pts = line.points {
                        Text(verbatim: ChargeBreakdownFormat.chipLabel(deltaPoints: pts))
                            .font(TelosType.scaleNumber)
                            .foregroundStyle(ChargeBreakdownFormat.chipColor(deltaPoints: pts))
                            .padding(.horizontal, TelosSpace.s)
                            .padding(.vertical, 2)
                            .background(ChargeBreakdownFormat.chipColor(deltaPoints: pts).opacity(0.14),
                                        in: Capsule(style: .continuous))
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilityText))
    }

    private static func glyph(_ trend: ChargeDriverLine.Trend) -> String {
        switch trend {
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .level: return "equal"
        }
    }

    private var accessibilityText: String {
        let value = line.value.map { line.kind.format($0) } ?? String(localized: "not measured")
        var parts = [line.kind.title, value, line.detail]
        if let pts = line.points { parts.append(ChargeBreakdownFormat.chipLabel(deltaPoints: pts)) }
        return parts.joined(separator: ". ")
    }
}

// MARK: - A trend chart

/// The days a range chip shows, ending on one day.
struct ChargeTrendWindow {
    let xDomain: ClosedRange<Date>
    /// The first moment drawn.
    let cutoff: Date

    init(endingOn dayKey: String, range: ChargeDetailRange) {
        let end = ChargeDetailBuilder.localNoon(dayKey) ?? Date()
        let start = Calendar.current.date(byAdding: .day, value: -(range.rawValue - 1), to: end) ?? end
        xDomain = start.addingTimeInterval(-43_200)...end.addingTimeInterval(43_200)
        cutoff = start.addingTimeInterval(-3_600)
    }
}

struct ChargeTrendSpec {
    let title: String
    let tint: Color
    /// Ascending by date.
    let points: [ChargeChartPoint]
    /// The point-in-time personal baseline, dashed. Empty when the metric has none.
    let baseline: [ChargeChartPoint]
    /// A flat dashed reference instead (Charge: the range's own average).
    let flatBaseline: Double?
    let baselineName: String
    /// The smallest y span drawn, so a flat week does not magnify noise.
    let minSpan: Double
    /// A deviation may lie below zero; every other metric's axis stops there.
    var allowsNegative = false
    let format: (Double) -> String

    /// One driver's history from `cutoff` on, with the reference its row names.
    static func metric(_ kind: ChargeDriverLine.Kind, _ model: ChargeDetailModel, from cutoff: Date) -> ChargeTrendSpec {
        let series = model.series(kind)
        let points = series.points.filter { $0.date >= cutoff }
        let line = model.lines.first { $0.kind == kind }
        var flat: Double?
        var name = String(localized: "Baseline")
        let minSpan: Double
        switch kind {
        case .hrv: minSpan = 6
        case .restingHr: minSpan = 4
        case .resp: minSpan = 1
        case .skinTemp:
            minSpan = 1
            if let last = points.last {
                // A deviation is measured from the personal normal, which is zero by definition.
                flat = VitalBands.isAbsoluteSkinTemp(last.value) ? line?.baseline : 0
            }
        case .rest:
            minSpan = 20
            flat = line?.baseline
            name = String(localized: "A good night")
        case .spo2:
            minSpan = 3
            flat = line?.baseline
            name = String(localized: "Average")
        }
        return ChargeTrendSpec(
            title: kind.title, tint: kind.tint, points: points,
            baseline: series.baseline.filter { $0.date >= cutoff },
            flatBaseline: points.isEmpty ? nil : flat, baselineName: name, minSpan: minSpan,
            allowsNegative: kind == .skinTemp, format: { kind.format($0) })
    }
}

/// A small line chart with a finger scrubber: a vertical rule on the nearest real day and a callout with
/// its date and value. The drag only scrubs once it moves sideways; a vertical drag is left to the page.
struct ChargeTrendCard: View {
    let spec: ChargeTrendSpec
    let xDomain: ClosedRange<Date>
    /// False where it already sits on a card, under a row that names the metric.
    var isFramed: Bool
    /// The day under the finger, shared by charts that are read together.
    var sharedDay: Binding<String?>?

    @State private var ownSelection: ChargeChartPoint? = nil
    /// Decided at the first real movement of a touch: true = scrub, false = the page is scrolling.
    @State private var scrubbing: Bool? = nil

    init(spec: ChargeTrendSpec, xDomain: ClosedRange<Date>, isFramed: Bool = true,
         sharedDay: Binding<String?>? = nil) {
        self.spec = spec
        self.xDomain = xDomain
        self.isFramed = isFramed
        self.sharedDay = sharedDay
    }

    private var selected: ChargeChartPoint? {
        guard let sharedDay else { return ownSelection }
        guard let day = sharedDay.wrappedValue else { return nil }
        return spec.points.first { $0.day == day }
    }

    private func setSelected(_ point: ChargeChartPoint?) {
        if let sharedDay { sharedDay.wrappedValue = point?.day } else { ownSelection = point }
    }

    var body: some View {
        if isFramed {
            StrandCard(padding: TelosSpace.l) { content }
        } else {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: TelosSpace.s) {
            if isFramed { header }
            if spec.points.isEmpty {
                Text("No readings in this range")
                    .font(TelosType.footnote)
                    .foregroundStyle(TelosColor.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                chart
                    .frame(height: 170)
            }
            if spec.flatBaseline != nil || !spec.baseline.isEmpty {
                legend
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: TelosSpace.s) {
            Text(verbatim: spec.title)
                .font(TelosType.headline)
                .foregroundStyle(TelosColor.textPrimary)
            Spacer(minLength: TelosSpace.s)
            Text(verbatim: spec.points.last.map { spec.format($0.value) } ?? TelosType.absent)
                .font(TelosType.numeralS)
                .foregroundStyle(spec.points.isEmpty ? TelosColor.textTertiary : TelosColor.textPrimary)
        }
    }

    private var legend: some View {
        HStack(spacing: TelosSpace.xs) {
            Path { p in
                p.move(to: CGPoint(x: 0, y: 1))
                p.addLine(to: CGPoint(x: 16, y: 1))
            }
            .stroke(TelosColor.textTertiary, style: StrokeStyle(lineWidth: TelosStroke.line, dash: [3, 3]))
            .frame(width: 16, height: 2)
            .accessibilityHidden(true)
            Text(verbatim: spec.baselineName)
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textTertiary)
        }
    }

    private var chart: some View {
        let domain = yDomain
        let pts = spec.points
        let base = spec.baseline
        let tint = spec.tint
        let symbol: CGFloat = pts.count > 40 ? 10 : 22
        return Chart {
            ForEach(base) { p in
                LineMark(x: .value("Day", p.date), y: .value("Value", p.value),
                         series: .value("Line", "b\(p.segment)"))
                    .foregroundStyle(TelosColor.textTertiary)
                    .lineStyle(StrokeStyle(lineWidth: TelosStroke.line, dash: [4, 4]))
            }
            if let flat = spec.flatBaseline {
                RuleMark(y: .value("Baseline", flat))
                    .foregroundStyle(TelosColor.textTertiary)
                    .lineStyle(StrokeStyle(lineWidth: TelosStroke.line, dash: [4, 4]))
            }
            ForEach(pts) { p in
                LineMark(x: .value("Day", p.date), y: .value("Value", p.value),
                         series: .value("Line", "v\(p.segment)"))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: TelosStroke.data, lineCap: .round, lineJoin: .round))
            }
            ForEach(pts) { p in
                PointMark(x: .value("Day", p.date), y: .value("Value", p.value))
                    .foregroundStyle(tint)
                    .symbolSize(symbol)
            }
            if let s = selected {
                RuleMark(x: .value("Day", s.date))
                    .foregroundStyle(TelosColor.textSecondary)
                    .lineStyle(StrokeStyle(lineWidth: TelosStroke.line))
                PointMark(x: .value("Day", s.date), y: .value("Value", s.value))
                    .foregroundStyle(tint)
                    .symbolSize(80)
            }
        }
        .chartXScale(domain: xDomain)
        .chartYScale(domain: domain)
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
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: TelosStroke.hair, dash: [1, 3]))
                    .foregroundStyle(TelosColor.lineStrong)
                AxisValueLabel()
                    .foregroundStyle(TelosColor.textTertiary)
                    .font(TelosType.scaleNumber)
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        // Simultaneous, so the page still scrolls when the drag turns out vertical.
                        .simultaneousGesture(scrubGesture(proxy: proxy, geo: geo))
                    if let s = selected {
                        callout(s)
                            .fixedSize()
                            .position(x: calloutX(s, proxy: proxy, geo: geo),
                                      y: proxy.plotRectCompat(in: geo).minY + 24)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilitySummary))
    }

    private func scrubGesture(proxy: ChartProxy, geo: GeometryProxy) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if scrubbing == nil {
                    let dx = abs(drag.translation.width)
                    let dy = abs(drag.translation.height)
                    // A touch reads the day at once; the first real movement decides scrub or scroll.
                    if dx > 6 || dy > 6 { scrubbing = dx >= dy }
                }
                guard scrubbing != false else {
                    if selected != nil { setSelected(nil) }
                    return
                }
                select(atX: drag.location.x, proxy: proxy, geo: geo)
            }
            .onEnded { _ in
                scrubbing = nil
                setSelected(nil)
            }
    }

    /// Snap to the nearest real day; a light tick on each new one.
    private func select(atX x: CGFloat, proxy: ChartProxy, geo: GeometryProxy) {
        guard !spec.points.isEmpty else { return }
        let plot = proxy.plotRectCompat(in: geo)
        guard let date = proxy.value(atX: x - plot.minX, as: Date.self) else { return }
        let nearest = spec.points.min(by: {
            abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
        })
        guard let nearest, nearest != selected else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { setSelected(nearest) }
        TelosHaptics.play(.select)
    }

    private func calloutX(_ p: ChargeChartPoint, proxy: ChartProxy, geo: GeometryProxy) -> CGFloat {
        let plot = proxy.plotRectCompat(in: geo)
        let x = (proxy.position(forX: p.date) ?? plot.width / 2) + plot.minX
        let half: CGFloat = 64
        guard geo.size.width > half * 2 else { return geo.size.width / 2 }
        return min(max(x, half), geo.size.width - half)
    }

    private func callout(_ p: ChargeChartPoint) -> some View {
        let reference = spec.baseline.first(where: { $0.day == p.day })?.value ?? spec.flatBaseline
        return VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: ChargeDetailText.dayLabel(p.date))
                .font(TelosType.caption)
                .foregroundStyle(TelosColor.textSecondary)
            Text(verbatim: spec.format(p.value))
                .font(TelosType.headline.monospacedDigit())
                .foregroundStyle(TelosColor.textPrimary)
            if let reference {
                Text(verbatim: "\(spec.baselineName) \(spec.format(reference))")
                    .font(TelosType.caption)
                    .foregroundStyle(TelosColor.textTertiary)
            }
        }
        .padding(.horizontal, TelosSpace.s)
        .padding(.vertical, TelosSpace.xs)
        .background(
            RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous)
                .fill(TelosColor.surfaceRaised)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TelosRadius.plate, style: .continuous)
                .stroke(spec.tint.opacity(0.6), lineWidth: TelosStroke.line)
        )
    }

    /// The data's range plus headroom above it, where the callout sits.
    private var yDomain: ClosedRange<Double> {
        var values = spec.points.map(\.value) + spec.baseline.map(\.value)
        if let flat = spec.flatBaseline { values.append(flat) }
        guard let lo = values.min(), let hi = values.max() else { return 0...1 }
        let span = max(hi - lo, spec.minSpan)
        let padded = lo - span * 0.15
        let lower = spec.allowsNegative ? padded : max(0, padded)
        let upper = max(hi + span * 0.6, lower + 1)
        return lower...upper
    }

    private var accessibilitySummary: String {
        let values = spec.points.map(\.value)
        guard let lo = values.min(), let hi = values.max(), let last = spec.points.last else {
            return spec.title
        }
        return "\(spec.title): \(spec.format(lo)) \u{2013} \(spec.format(hi)), \(spec.format(last.value)), \(ChargeDetailText.dayLabel(last.date))"
    }
}

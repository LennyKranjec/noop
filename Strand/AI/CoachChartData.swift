import Foundation

// CoachChartData.swift — the series behind an inline chart in a coach reply.
//
// THE CHART DRAWS LOCAL DATA ONLY. The model writes `[[chart:hrv:30]]` and nothing else; every point
// comes from the same stores the Biometrics cards and Explore read (`Repository.exploreSeries`, the
// level ledger, the weigh-ins). A model cannot put a number on this chart.
//
// READ ONCE per message and token (`CoachChartCache`): a row that scrolls back into view finds its
// series in memory and draws at once, at the same height. The windowing and scaling run off the main actor.

/// One day on an inline chart, in display units.
struct CoachChartPoint: Equatable, Sendable {
    let day: String
    let date: Date
    let value: Double
}

/// What an inline chart draws: at least two points, already placed on a 0…1 square.
struct CoachChartSeries: Equatable, Sendable {
    let token: CoachChartToken
    /// Ascending by day.
    let points: [CoachChartPoint]
    /// Each point's x across the window (oldest day 0, today 1) and y between the window's min and max.
    let xs: [Double]
    let ys: [Double]
    let unit: String

    var last: CoachChartPoint { points[points.count - 1] }
}

/// A chart's state for one message: not read yet, nothing to draw, or ready.
enum CoachChartLoad: Equatable {
    case pending
    case empty
    case ready(CoachChartSeries)
}

extension CoachChartMetric {
    /// The card's title: the names the Biometrics and Explore screens use.
    var title: String {
        switch self {
        case .charge: return String(localized: "Charge")
        case .hrv: return String(localized: "Heart Rate Variability")
        case .rhr: return String(localized: "Resting Heart Rate")
        case .rest: return String(localized: "Rest")
        case .sleep: return String(localized: "Asleep Time")
        case .effort: return String(localized: "Effort")
        case .level: return String(localized: "Level")
        case .stress: return String(localized: "Day Stress")
        case .weight: return String(localized: "Weight")
        case .steps: return String(localized: "Steps")
        case .vo2max: return String(localized: "VO₂ Max")
        case .resp: return String(localized: "Respiratory Rate")
        }
    }

    func unit(imperial: Bool) -> String {
        switch self {
        case .charge, .rest: return "%"
        case .hrv: return "ms"
        case .rhr: return "bpm"
        case .sleep: return "h"
        case .effort: return "/100"
        case .level, .steps: return ""
        case .stress: return "/3"
        case .weight: return imperial ? "lb" : "kg"
        case .vo2max: return "ml/kg/min"
        case .resp: return "/min"
        }
    }

    var decimals: Int {
        switch self {
        case .charge, .rest, .hrv, .rhr, .steps: return 0
        case .sleep, .effort, .level, .stress, .weight, .vo2max, .resp: return 1
        }
    }

    /// A stored value in the unit the card shows.
    func display(_ stored: Double, imperial: Bool) -> Double {
        switch self {
        case .sleep: return stored / 60                 // minutes asleep → hours
        case .weight: return imperial ? stored * 2.204_62 : stored
        default: return stored
        }
    }

    /// Where a zero is "not measured" rather than a reading (no HRV is not an HRV of 0).
    var zeroIsMissing: Bool {
        switch self {
        case .hrv, .rhr, .sleep, .weight, .steps, .vo2max, .resp: return true
        case .charge, .rest, .effort, .level, .stress: return false
        }
    }
}

@MainActor
enum CoachChartData {

    /// The token's series over its window, ending today. Nil when fewer than two days carry a value.
    static func load(_ token: CoachChartToken, repo: Repository, now: Date = Date()) async -> CoachChartSeries? {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let startDate = calendar.date(byAdding: .day, value: -(token.days - 1), to: today) ?? today
        let start = Repository.localDayKey(startDate)
        let end = Repository.localDayKey(now)
        // A little slack: `exploreSeries` counts back in seconds, the window is in calendar days.
        let lookback = token.days + 2
        let imperial = (UnitSystem(rawValue: UserDefaults.standard.string(forKey: UnitPrefs.systemKey) ?? "")
            ?? .metric) == .imperial

        var raw: [(day: String, value: Double)] = []
        switch token.metric {
        case .charge: raw = await repo.exploreSeries(key: "recovery", source: "my-whoop", days: lookback)
        case .hrv: raw = await repo.exploreSeries(key: "hrv", source: "my-whoop", days: lookback)
        case .rhr: raw = await repo.exploreSeries(key: "rhr", source: "my-whoop", days: lookback)
        case .rest: raw = await repo.exploreSeries(key: "sleep_performance", source: "my-whoop", days: lookback)
        case .sleep: raw = await repo.exploreSeries(key: "sleep_total_min", source: "my-whoop", days: lookback)
        case .effort: raw = await repo.exploreSeries(key: "strain", source: "my-whoop", days: lookback)
        case .resp: raw = await repo.exploreSeries(key: "resp_rate", source: "my-whoop", days: lookback)
        // Day Stress 0–3: the Stress screen's own per-day figure, stored values winning their day.
        case .stress: raw = await repo.exploreSeries(key: "stress", source: "my-whoop", days: lookback)
        case .steps:
            raw = await repo.exploreSeries(key: "steps", source: "my-whoop", days: lookback)
            if raw.isEmpty { raw = await repo.exploreSeries(key: "steps", source: "apple-health", days: lookback) }
        case .vo2max:
            raw = await repo.exploreSeries(key: "vo2max_est", source: "my-whoop", days: lookback)
            if raw.isEmpty { raw = await repo.exploreSeries(key: "vo2max", source: "apple-health", days: lookback) }
        case .weight:
            // The morning weigh-ins first, so an Apple Health reading on the same day wins it.
            let manual = await repo.series(key: "weight", source: Repository.manualWeightSource, days: lookback)
            let health = await repo.exploreSeries(key: "weight", source: Repository.appleHealthSource, days: lookback)
            raw = manual + health
        case .level:
            // The frozen daily levels: what the strip and the timeline show for each day.
            raw = LevelLedger.shared.entries(from: start, through: end).map { (day: $0.day, value: $0.level) }
        }
        let rows = raw.map { CoachChartRawPoint(day: $0.day, value: $0.value) }
        return await Task.detached(priority: .userInitiated) {
            CoachChartData.build(rows, token: token, start: start, end: end, imperial: imperial)
        }.value
    }

    /// Window, de-duplicate (the later row wins a day), convert and scale. Pure.
    nonisolated static func build(_ rows: [CoachChartRawPoint], token: CoachChartToken,
                                  start: String, end: String, imperial: Bool) -> CoachChartSeries? {
        let metric = token.metric
        var byDay: [String: Double] = [:]
        for row in rows {
            let day = String(row.day.prefix(10))
            guard day >= start, day <= end, row.value.isFinite else { continue }
            byDay[day] = row.value
        }
        var points: [CoachChartPoint] = []
        for day in byDay.keys.sorted() {
            guard let stored = byDay[day], let date = dayDate(day) else { continue }
            let value = metric.display(stored, imperial: imperial)
            if metric.zeroIsMissing && value <= 0 { continue }
            points.append(CoachChartPoint(day: day, date: date, value: value))
        }
        guard points.count >= 2, let startDate = dayDate(start), let endDate = dayDate(end) else { return nil }
        let span = max(endDate.timeIntervalSince(startDate), 1)
        let values = points.map(\.value)
        let lo = values.min() ?? 0
        let hi = values.max() ?? 1
        let range = hi - lo
        let xs = points.map { min(max($0.date.timeIntervalSince(startDate) / span, 0), 1) }
        let ys = values.map { range < 1e-9 ? 0.5 : ($0 - lo) / range }
        return CoachChartSeries(token: token, points: points, xs: xs, ys: ys, unit: metric.unit(imperial: imperial))
    }

    /// Local noon of a "yyyy-MM-dd" key, so no DST shift moves it onto a neighbouring day.
    nonisolated static func dayDate(_ key: String) -> Date? {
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

/// A stored reading as read, before windowing.
struct CoachChartRawPoint: Sendable {
    let day: String
    let value: Double
}

/// Inline-chart series by message and token. Read once; a row rebuilt by the lazy stack finds its
/// result here. Lock-guarded so a view's init can read it; the load itself runs on the main actor.
final class CoachChartCache: @unchecked Sendable {
    static let shared = CoachChartCache()

    private let lock = NSLock()
    private var done: [String: CoachChartLoad] = [:]
    private var inFlight: [String: Task<CoachChartLoad, Never>] = [:]

    private static func key(_ messageId: UUID, _ token: CoachChartToken) -> String {
        messageId.uuidString + "|" + token.cacheKey
    }

    /// What is known now, without reading anything.
    func state(messageId: UUID, token: CoachChartToken) -> CoachChartLoad {
        lock.lock()
        defer { lock.unlock() }
        return done[Self.key(messageId, token)] ?? .pending
    }

    /// Read the series once; a second caller while the first is reading waits for the same read.
    @MainActor
    func load(messageId: UUID, token: CoachChartToken, repo: Repository) async -> CoachChartLoad {
        let key = Self.key(messageId, token)
        let known = lookup(key)
        if let hit = known.done { return hit }
        if let running = known.running { return await running.value }

        let task = Task { @MainActor () -> CoachChartLoad in
            guard let series = await CoachChartData.load(token, repo: repo) else { return .empty }
            return .ready(series)
        }
        begin(key, task)
        let result = await task.value
        finish(key, result)
        return result
    }

    // The lock is only ever taken in these synchronous helpers, never across an await.

    private func lookup(_ key: String) -> (done: CoachChartLoad?, running: Task<CoachChartLoad, Never>?) {
        lock.lock()
        defer { lock.unlock() }
        return (done[key], inFlight[key])
    }

    private func begin(_ key: String, _ task: Task<CoachChartLoad, Never>) {
        lock.lock()
        defer { lock.unlock() }
        inFlight[key] = task
    }

    private func finish(_ key: String, _ result: CoachChartLoad) {
        lock.lock()
        defer { lock.unlock() }
        inFlight[key] = nil
        // Bounded: the transcript holds at most 40 messages, each with at most one chart.
        if done.count > 120 { done.removeAll() }
        done[key] = result
    }
}

// MARK: - The prompt side

/// How the model is told about inline charts. Appended to the chat's streamed system prompt only (the chat
/// and the brief in the transcript), never to a headless generation: a notification cannot draw a chart.
enum CoachChartPrompt {
    static let rule = """
    INLINE CHART (optional): the app can draw a small chart of the user's own stored data inside your \
    reply. To place one, write a token ALONE on its own line, directly after the sentence it supports:
    [[chart:KEY:DAYS]]
    KEY is exactly one of: charge (Charge score), hrv (HRV), rhr (resting heart rate), rest (Rest sleep \
    score), sleep (hours asleep), effort (Effort), level (the Level), stress (Day Stress), weight, steps, \
    vo2max, resp (respiratory rate). DAYS is 7 to 90.
    Rules: at most ONE chart per reply, only for the single most important value your answer relies on, \
    and only when its course over time actually helps. Never write values for the chart: the app draws \
    only the stored data. Never mention or explain the token. No other keys.
    Example (the numbers are only an illustration):
    Your HRV was **41 ms** on 11 Dec, about 15 % under your 30-day average.
    [[chart:hrv:30]]
    Keep today to an easy Zone 2 session.
    Second example: a sleep question answered with "You averaged **6.1 h** asleep this week." followed by \
    the line [[chart:sleep:14]].
    """
}

extension AICoachEngine {
    /// `base` with the inline-chart rule appended once.
    static func withChartTokens(_ base: String) -> String {
        base.contains(CoachChartPrompt.rule) ? base : base + "\n\n" + CoachChartPrompt.rule
    }
}

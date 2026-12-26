#if os(iOS)
import Foundation
import AppIntents
import StrandDesign

// WaterWidgetStore.swift — the water widget's + and −, without opening the app.
//
// THE WIDGET CANNOT WRITE THE LOG ITSELF. The day's water lives in the app's own SQLite database and
// its per-drink entries in the app's own defaults, and neither is in the App Group the extension can
// reach. So a tap is recorded HERE, in the shared group, as a pending change, and the widget draws the
// published total plus whatever is pending — the wearer sees the glass land at once.
//
// THE APP PICKS IT UP AS SOON AS IT CAN. The tap posts a Darwin notification; the app, which keeps
// running in the background for the strap, writes the queued taps into the real log the moment it hears
// it, and again whenever it comes to the front. Nothing is lost if it is not running: the queue simply waits.
// It never empties the queue: it publishes which taps its total contains (see `WaterTapLedger`).
//
// A CHANGE CARRIES ITS DAY. A glass tapped at 23:59 belongs to the day it was tapped on, even if the app
// only drains it after midnight.

public enum WaterWidgetStore {

    /// The glass one tap adds or removes. The Today tile's own glass, so both surfaces agree.
    public static let glassMl = 250
    /// The widget's kind, for a targeted reload.
    public static let widgetKind = "TelosWaterWidget"
    /// Posted across processes when the queue grows.
    public static let darwinName = "com.telos.noop.water.pending"

    private static let key = "noop.water.pending"

    private static var defaults: UserDefaults? { UserDefaults(suiteName: WidgetSnapshot.suiteName) }

    /// Two taps handled at once in the extension must not read the same queue and write over each other.
    private static let lock = NSLock()

    /// Every tap still in the queue, counted already or not. WRITTEN BY THE WIDGET ALONE.
    public static func queue() -> [WaterTap] {
        guard let data = defaults?.data(forKey: key),
              let items = try? JSONDecoder().decode([WaterTap].self, from: data) else { return [] }
        return items
    }

    /// Queue a change, and tell the app.
    public static func enqueue(ml: Int, day: String, at: Date = Date()) {
        guard ml != 0, let defaults else { return }
        lock.lock()
        let items = WaterTapLedger.enqueuing(WaterTap(day: day, ml: ml, at: at), onto: queue(),
                                             applied: WidgetSnapshot.load()?.waterAppliedTaps ?? [])
        if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: key) }
        lock.unlock()
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(darwinName as CFString), nil, nil, true)
    }

    /// What the widget shows on the day of `now`: the published figures plus the taps they do not hold yet.
    /// `queue` must be read BEFORE `snapshot`: the other way round, a tap counted and pruned in between would
    /// be in neither.
    public static func shown(queue: [WaterTap], snapshot: WidgetSnapshot?,
                             now: Date = Date()) -> (ml: Int, windows: [Int]) {
        WaterTapLedger.shown(day: WidgetSnapshot.dayKey(now), queue: queue, publishedDay: snapshot?.waterDay,
                             publishedMl: snapshot?.waterMl, publishedWindows: snapshot?.waterWindowMl,
                             applied: snapshot?.waterAppliedTaps)
    }
}

/// + one glass.
public struct AddWaterIntent: AppIntent {
    public static var title: LocalizedStringResource = "Add a glass of water"
    public static var description = IntentDescription("Logs one glass of water without opening the app.")
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        WaterWidgetStore.enqueue(ml: WaterWidgetStore.glassMl, day: WidgetSnapshot.dayKey())
        // WidgetKit redraws the widget itself when this returns.
        return .result()
    }
}

/// − one glass. Never takes the shown total below zero.
public struct RemoveWaterIntent: AppIntent {
    public static var title: LocalizedStringResource = "Remove a glass of water"
    public static var description = IntentDescription("Takes back the last glass of water without opening the app.")
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        let queue = WaterWidgetStore.queue()
        let shown = WaterWidgetStore.shown(queue: queue, snapshot: WidgetSnapshot.load()).ml
        let amount = min(WaterWidgetStore.glassMl, shown)
        if amount > 0 {
            WaterWidgetStore.enqueue(ml: -amount, day: WidgetSnapshot.dayKey())
        }
        // WidgetKit redraws the widget itself when this returns.
        return .result()
    }
}
#endif

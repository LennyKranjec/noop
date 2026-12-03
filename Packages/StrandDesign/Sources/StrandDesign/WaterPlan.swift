import Foundation

// WaterPlan.swift — the wearer's own drinking plan: how the day's water is spread over the day.
//
// ONE LIST, read by the water widget, the Today tile and the hydration screen, so the three can never disagree
// about which window it is or how much belongs to it. It lives in this package because it is the only one the
// widget extension links. Pure: dates in, numbers out.

/// One window of the plan. Minutes are local minutes of the day; the end is exclusive.
public struct WaterSlot: Equatable, Sendable, Identifiable {
    public let startMinute: Int
    public let endMinute: Int
    /// What to drink in the window, in ml — or, when `isLimit`, the most to drink.
    public let targetMl: Int
    /// The window has a ceiling instead of a target (the evening: sips only).
    public let isLimit: Bool
    public let hint: String

    public var id: Int { startMinute }

    /// "7:00–12:00", or "ab 18:30" for the window that runs to midnight.
    public var label: String {
        endMinute >= WaterPlan.minutesPerDay
            ? "ab \(Self.clock(startMinute))"
            : "\(Self.clock(startMinute))–\(Self.clock(endMinute))"
    }

    private static func clock(_ minute: Int) -> String {
        "\(minute / 60):" + (minute % 60 < 10 ? "0" : "") + "\(minute % 60)"
    }
}

public enum WaterPlan {

    public static let minutesPerDay = 24 * 60

    /// The wearer's plan (2026-12-03).
    public static let slots: [WaterSlot] = [
        WaterSlot(startMinute: 390, endMinute: 420, targetMl: 500, isLimit: false,
                  hint: "direkt nach dem Aufstehen"),
        WaterSlot(startMinute: 420, endMinute: 720, targetMl: 1250, isLimit: false,
                  hint: "etwa 250 ml pro Stunde"),
        WaterSlot(startMinute: 720, endMinute: 900, targetMl: 1000, isLimit: false,
                  hint: "inkl. Mittagessen"),
        WaterSlot(startMinute: 900, endMinute: 1080, targetMl: 1000, isLimit: false,
                  hint: "rund um den Sport, an Sporttagen eher mehr"),
        WaterSlot(startMinute: 1080, endMinute: 1110, targetMl: 250, isLimit: false,
                  hint: "zum Abendessen"),
        WaterSlot(startMinute: 1110, endMinute: minutesPerDay, targetMl: 200, isLimit: true,
                  hint: "nur Schlucke, wenn du Durst hast"),
    ]

    /// The day's target: every window with a target. The evening ceiling is not a target.
    public static let dayTargetMl: Int = slots.filter { !$0.isLimit }.reduce(0) { $0 + $1.targetMl }

    /// The window to SHOW at `date`. Before the first one starts, that is the first one.
    public static func index(at date: Date, calendar: Calendar = .current) -> Int {
        countingIndex(at: date, calendar: calendar) ?? 0
    }

    /// The window a drink at `date` COUNTS in, or nil before the first one starts.
    public static func countingIndex(at date: Date, calendar: Calendar = .current) -> Int? {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        return slots.firstIndex { minute >= $0.startMinute && minute < $0.endMinute }
    }

    /// What was drunk in each window, over one day's drinks. Same order as `slots`.
    public static func totals(_ drinks: [(at: Date, ml: Int)], calendar: Calendar = .current) -> [Int] {
        var out = [Int](repeating: 0, count: slots.count)
        for drink in drinks {
            guard let i = countingIndex(at: drink.at, calendar: calendar) else { continue }
            out[i] += drink.ml
        }
        return out
    }

    /// The window starts still ahead of `date` on its own day — when a widget has to redraw by itself.
    public static func upcomingStarts(after date: Date, calendar: Calendar = .current) -> [Date] {
        slots.compactMap { slot in
            calendar.date(bySettingHour: slot.startMinute / 60, minute: slot.startMinute % 60, second: 0, of: date)
        }.filter { $0 > date }
    }

    /// "1,25 L" on a German phone, "1.25 L" on an English one. No unit when `unit` is false.
    public static func litres(_ ml: Int, unit: Bool = true, locale: Locale = .current) -> String {
        String(format: "%.2f", locale: locale, Double(ml) / 1000) + (unit ? " L" : "")
    }

    /// "0,50 / 1,25 L", or "0,10 / max. 0,20 L" for the evening.
    public static func progress(_ ml: Int, of slot: WaterSlot, locale: Locale = .current) -> String {
        litres(ml, unit: false, locale: locale) + " / " + (slot.isLimit ? "max. " : "")
            + litres(slot.targetMl, locale: locale)
    }

    /// How full the window is, 0–1.
    public static func fraction(_ ml: Int, of slot: WaterSlot) -> Double {
        slot.targetMl > 0 ? min(1, max(0, Double(ml) / Double(slot.targetMl))) : 0
    }
}

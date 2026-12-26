import Foundation

// WaterTapLedger.swift — how a tap on the water widget travels into the app's log without ever being lost,
// counted twice, or missing from the figure for a moment.
//
// ONE WRITER PER RECORD. The widget alone writes the queue of taps; the app alone writes the published figures,
// and with them the ids of the taps those figures already contain. The widget shows the published figure plus
// every tap whose id is not in that list. So a tap stops being "waiting" in the very write that adds it to the
// total, and the shown figure is the same before, during and after the hand-over.
//
// It replaces a queue the app emptied BEFORE the total was published: a redraw landing in between showed the
// old total and no waiting tap, which read as "the button did nothing". Pure, so it is tested.

/// One tap: a signed amount in ml on a local day.
public struct WaterTap: Codable, Equatable, Sendable {
    public let id: String
    public let day: String
    public let ml: Int
    public let at: Date

    public init(id: String = String(UUID().uuidString.prefix(13)), day: String, ml: Int, at: Date) {
        self.id = id
        self.day = day
        self.ml = ml
        self.at = at
    }

    private enum CodingKeys: String, CodingKey { case id, day, ml, at }

    /// A queue written by an older build has no ids: both processes derive the same one from the tap itself.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        ml = try c.decode(Int.self, forKey: .ml)
        at = try c.decode(Date.self, forKey: .at)
        id = try c.decodeIfPresent(String.self, forKey: .id)
            ?? "\(day)|\(ml)|\(Int((at.timeIntervalSince1970 * 1000).rounded()))"
    }
}

public enum WaterTapLedger {

    /// Ids remembered as counted. Far more taps than can wait while the app is not running.
    public static let rememberedCap = 300

    /// The taps the published figures do not contain yet.
    public static func waiting(_ queue: [WaterTap], applied: [String]) -> [WaterTap] {
        let done = Set(applied)
        return queue.filter { !done.contains($0.id) }
    }

    /// The queue after `tap`. The one place it is pruned, by its one writer.
    public static func enqueuing(_ tap: WaterTap, onto queue: [WaterTap], applied: [String]) -> [WaterTap] {
        waiting(queue, applied: applied) + [tap]
    }

    /// `applied` with `id` in it, oldest forgotten first.
    public static func remembering(_ id: String, in applied: [String]) -> [String] {
        applied.contains(id) ? applied : Array((applied + [id]).suffix(rememberedCap))
    }

    /// What to show for `day`: the published figures, if they are that day's, plus the taps still waiting.
    public static func shown(day: String, queue: [WaterTap], publishedDay: String?, publishedMl: Int?,
                             publishedWindows: [Int]?, applied: [String]?,
                             calendar: Calendar = .current) -> (ml: Int, windows: [Int]) {
        let current = publishedDay == day
        let open = waiting(queue, applied: applied ?? []).filter { $0.day == day }
        let ml = (current ? publishedMl ?? 0 : 0) + open.reduce(0) { $0 + $1.ml }
        let base = current ? publishedWindows ?? [] : []
        let added = WaterPlan.totals(open.map { (at: $0.at, ml: $0.ml) }, calendar: calendar)
        let windows = added.indices.map { max(0, (base.indices.contains($0) ? base[$0] : 0) + added[$0]) }
        return (max(0, ml), windows)
    }
}

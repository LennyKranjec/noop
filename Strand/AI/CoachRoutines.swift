import Foundation

// CoachRoutines.swift — the fixed points of the wearer's day, as constraints the coach plans around.
//
// Replaces the free-text Goals. A goal said what the training was FOR; it did not say when the wearer
// gets up, when they have to be at work, or that they cannot train before seven. Without those the
// coach planned an evening session for someone who is in bed at nine, and a morning run for someone
// whose alarm is at six-fifteen — advice that was reasonable and could not be followed.
//
// SO THE ROUTINES ARE CONSTRAINTS, handed to the coach on every session and every generated directive,
// and stated as such: plan inside them, never across them.
//
// A few fixed fields — the ones every plan collides with — and a free list for everything else, because
// a routine is as often "school run 07:45–08:15 on weekdays" as it is a time.

struct CoachRoutineEntry: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var title: String
    var detail: String
}

/// One timed step of the morning (owner, 2026-12): Home's State card shows them as a short timeline.
struct CoachMorningItem: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    /// Minutes past midnight.
    var start: Int
    /// Minutes past midnight; nil = a point (the State card gives it half an hour).
    var end: Int?
    var title: String
    /// An SF Symbol name, from `CoachMorningItem.symbols`.
    var symbol: String

    /// The icons the editor offers.
    static let symbols = ["sunrise", "sun.max", "lamp.desk", "cup.and.saucer", "fork.knife", "shower",
                          "figure.walk", "book", "drop", "alarm"]
}

struct CoachRoutineSet: Codable, Equatable {
    /// Minutes past midnight; nil when not set.
    var wake: Int?
    var bed: Int?
    var workStart: Int?
    var workEnd: Int?
    var caffeineCutoff: Int?
    var training: String = ""
    var meals: String = ""
    var entries: [CoachRoutineEntry] = []
    /// The morning's timed steps, in the order they were added (sorted where shown).
    var morning: [CoachMorningItem] = []

    var isEmpty: Bool {
        wake == nil && bed == nil && workStart == nil && workEnd == nil && caffeineCutoff == nil
            && training.trimmingCharacters(in: .whitespaces).isEmpty
            && meals.trimmingCharacters(in: .whitespaces).isEmpty
            && entries.allSatisfy { $0.title.trimmingCharacters(in: .whitespaces).isEmpty }
            && morningItems.isEmpty
    }

    /// The morning steps that have a title, by start time.
    var morningItems: [CoachMorningItem] {
        morning
            .filter { !$0.title.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.start < $1.start }
    }

    private enum CodingKeys: String, CodingKey {
        case wake, bed, workStart, workEnd, caffeineCutoff, training, meals, entries, morning
    }
}

extension CoachRoutineSet {
    /// Every field optional on the way in, so a set saved before a field existed still reads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        wake = try c.decodeIfPresent(Int.self, forKey: .wake)
        bed = try c.decodeIfPresent(Int.self, forKey: .bed)
        workStart = try c.decodeIfPresent(Int.self, forKey: .workStart)
        workEnd = try c.decodeIfPresent(Int.self, forKey: .workEnd)
        caffeineCutoff = try c.decodeIfPresent(Int.self, forKey: .caffeineCutoff)
        training = try c.decodeIfPresent(String.self, forKey: .training) ?? ""
        meals = try c.decodeIfPresent(String.self, forKey: .meals) ?? ""
        entries = try c.decodeIfPresent([CoachRoutineEntry].self, forKey: .entries) ?? []
        morning = (try? c.decodeIfPresent([CoachMorningItem].self, forKey: .morning)) ?? []
    }
}

enum CoachRoutines {

    static let key = "coach.routines.v1"

    static func read(_ d: UserDefaults = .standard) -> CoachRoutineSet {
        guard let data = d.data(forKey: key),
              let set = try? JSONDecoder().decode(CoachRoutineSet.self, from: data)
        else { return CoachRoutineSet() }
        return set
    }

    static func write(_ set: CoachRoutineSet, _ d: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(set) else { return }
        d.set(data, forKey: key)
    }

    static func clock(_ minutes: Int) -> String {
        String(format: "%02d:%02d", (minutes / 60) % 24, minutes % 60)
    }

    /// The constraints block, or nil when nothing is set.
    ///
    /// Nil rather than "no routines": the absence of routines is not a thing to plan around.
    static func promptSection(_ d: UserDefaults = .standard) -> String? {
        let r = read(d)
        guard !r.isEmpty else { return nil }
        var lines: [String] = []
        if let w = r.wake { lines.append("- Wakes at \(clock(w))") }
        if let b = r.bed { lines.append("- In bed by \(clock(b))") }
        switch (r.workStart, r.workEnd) {
        case let (s?, e?): lines.append("- Works \(clock(s))–\(clock(e))")
        case let (s?, nil): lines.append("- Work starts \(clock(s))")
        case let (nil, e?): lines.append("- Work ends \(clock(e))")
        default: break
        }
        if let c = r.caffeineCutoff { lines.append("- No caffeine after \(clock(c))") }
        let training = r.training.trimmingCharacters(in: .whitespacesAndNewlines)
        if !training.isEmpty { lines.append("- Training: \(training)") }
        let meals = r.meals.trimmingCharacters(in: .whitespacesAndNewlines)
        if !meals.isEmpty { lines.append("- Meals: \(meals)") }
        for e in r.entries {
            let title = e.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let detail = e.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append("- \(title)" + (detail.isEmpty ? "" : ": \(detail)"))
        }
        for m in r.morningItems {
            let span = clock(m.start) + (m.end.map { "–" + clock($0) } ?? "")
            lines.append("- Morning \(span): " + m.title.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !lines.isEmpty else { return nil }
        return "THEIR ROUTINES — hard constraints. Every plan, time and directive you give must fit inside "
            + "these; never schedule anything that collides with them:\n" + lines.joined(separator: "\n")
    }
}

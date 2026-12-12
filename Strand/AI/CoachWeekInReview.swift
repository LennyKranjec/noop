import Foundation
import WhoopStore

// CoachWeekInReview.swift — the Sunday paragraph of the morning coach brief.
//
// On a Sunday the brief adds a short week in review: this week against last week for Charge, Effort,
// Rest, resting HR and HRV, the biggest mover, and one focus for next week. The figures are worked out
// here from the same daily rows the rest of the coach reads (NOOP's own Charge / Effort / Rest, the
// daily HRV and resting HR), and the biggest mover is picked in code so the model reports it rather than
// guessing it.

enum CoachWeekInReview {

    /// Whether `date` is a Sunday in the wearer's calendar.
    static func isSunday(_ date: Date, calendar: Calendar = .current) -> Bool {
        calendar.component(.weekday, from: date) == 1
    }

    /// The brief's extra instruction and figures, or nil when it is not Sunday or there is too little data.
    @MainActor
    static func block(repo: Repository, now: Date = Date()) async -> String? {
        guard isSunday(now) else { return nil }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let thisStart = Repository.localDayKey(calendar.date(byAdding: .day, value: -6, to: today) ?? today)
        let lastStart = Repository.localDayKey(calendar.date(byAdding: .day, value: -13, to: today) ?? today)
        let end = Repository.localDayKey(now)

        let own = await repo.noopRecentDays(days: 15)
        let days = repo.days.filter { $0.day >= lastStart && $0.day <= end }

        func split(_ rows: [(day: String, value: Double)]) -> (this: Double?, last: Double?) {
            let this = rows.filter { $0.day >= thisStart }.map(\.value)
            let last = rows.filter { $0.day < thisStart && $0.day >= lastStart }.map(\.value)
            func mean(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.reduce(0, +) / Double(xs.count) }
            return (mean(this), mean(last))
        }
        let ownRows = own.filter { $0.day >= lastStart && $0.day <= end }
        struct Row {
            let name: String
            let unit: String
            let this: Double?
            let last: Double?
        }
        func row(_ name: String, _ unit: String, _ values: [(day: String, value: Double)]) -> Row {
            let pair = split(values)
            return Row(name: name, unit: unit, this: pair.this, last: pair.last)
        }
        let metrics: [Row] = [
            row("Charge", "", ownRows.compactMap { r in r.charge.map { (day: r.day, value: $0) } }),
            row("Effort", "", ownRows.compactMap { r in r.effort.map { (day: r.day, value: $0) } }),
            row("Rest", "", ownRows.compactMap { r in r.rest.map { (day: r.day, value: $0) } }),
            row("Resting HR", " bpm", days.compactMap { d in d.restingHr.map { (day: d.day, value: Double($0)) } }),
            row("HRV", " ms", days.compactMap { d in d.avgHrv.map { (day: d.day, value: $0) } }),
        ]

        var lines: [String] = []
        var mover: (name: String, change: Double)? = nil
        for m in metrics {
            guard let this = m.this else {
                lines.append("- \(m.name): not measured this week.")
                continue
            }
            var line = String(format: "- %@: %.0f%@ this week", m.name, this, m.unit)
            if let last = m.last {
                line += String(format: " vs %.0f%@ the week before", last, m.unit)
                if abs(last) > 0.001 {
                    let change = (this - last) / abs(last)
                    if abs(change) > abs(mover?.change ?? 0) { mover = (name: m.name, change: change) }
                }
            }
            lines.append(line + ".")
        }
        guard lines.contains(where: { !$0.hasSuffix("not measured this week.") }) else { return nil }

        var s = "IT IS SUNDAY: after the three parts, add ONE short week-in-review paragraph (3-4 sentences): "
        s += "this week against last week for Charge, Effort, Rest, resting HR and HRV, the biggest mover, "
        s += "and one focus for next week. Use only these figures (week \(thisStart) to \(end) vs "
        s += "\(lastStart) to the day before \(thisStart), daily means):\n"
        s += lines.joined(separator: "\n")
        if let mover {
            s += String(format: "\nBiggest mover (app estimate, relative change): %@, %+.0f%%.", mover.name, mover.change * 100)
        }
        return s
    }
}

import Foundation

// WeightReading.swift — one body weight: the morning weigh-in or Apple Health's, whichever is newer.
//
// THE SERIES IS `Repository.weightByDay`: both sources merged by day, the weigh-in winning a day both
// carry. Everything here is pure, so Home's tile and the weigh-in page pick the same reading.

struct WeightReading: Equatable {
    /// "yyyy-MM-dd".
    let day: String
    let kg: Double

    /// The newest reading on or before `dayKey` in an oldest-first day series. Pure.
    static func latest(_ series: [(day: String, value: Double)], onOrBefore dayKey: String) -> WeightReading? {
        for p in series.reversed() where p.day <= dayKey && p.value.isFinite && p.value > 0 {
            return WeightReading(day: p.day, kg: p.value)
        }
        return nil
    }

    /// The newest reading strictly before `dayKey` (the one a new weigh-in is compared with). Pure.
    static func before(_ series: [(day: String, value: Double)], dayKey: String) -> WeightReading? {
        for p in series.reversed() where p.day < dayKey && p.value.isFinite && p.value > 0 {
            return WeightReading(day: p.day, kg: p.value)
        }
        return nil
    }

    /// The number alone, one decimal, in the wearer's body unit ("74.5" / "164.2").
    static func number(_ kg: Double, system: UnitSystem) -> String {
        let v = system == .imperial ? UnitFormatter.kgToPounds(kg) : kg
        return String(format: "%.1f", locale: AppLanguage.activeLocale, v)
    }

    /// A short date for a reading that is not the day on screen ("10 Dec"). Nil for an unparseable key.
    static func shortDate(_ dayKey: String) -> String? {
        let parts = dayKey.prefix(10).split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = 12
        guard let date = Calendar.current.date(from: c) else { return nil }
        return date.formatted(.dateTime.day().month(.abbreviated).locale(AppLanguage.activeLocale))
    }
}

import Foundation

// LifeInWeeks.swift — the life-in-weeks page of the morning flow: days lived, days left, the week grid.
//
// THE END DATE IS AN AVERAGE, NOT A FORECAST. It is the date of birth plus the average life expectancy at
// birth in Germany for the wearer's sex (Destatis), nothing personal folded in. Whole years go through the
// calendar (so a 29 February birth lands where the calendar puts it), the fractional year is added as days
// (fraction × 365.2425).
//
// DAYS ARE CALENDAR DAYS between local start-of-day dates, so a daylight-saving change never shaves or adds
// one. Remaining days are clamped at 0: past the average, the page says 0 rather than a negative number.
//
// THE GRID IS 52 WEEKS TO A ROW. Week `i` (0-based, counted from the birth date in whole weeks) sits at row
// `i / 52`, column `i % 52`. The counts are exact; the rows are the classic one-row-per-year picture.
public enum LifeInWeeks {

    // MARK: - Life expectancy

    // Destatis, Lebenserwartung bei Geburt 2025 (Pressemitteilung vom 7. Juli 2026).
    public static let expectancyMaleYears: Double = 79.1
    public static let expectancyFemaleYears: Double = 83.6
    /// The mean of the two, for "nonbinary" or an unknown sex.
    public static let expectancyOtherYears: Double = 81.35

    /// The Gregorian mean year, for the fractional part of the expectancy.
    public static let daysPerYear: Double = 365.2425
    /// Dots per grid row: one row per year of life.
    public static let weeksPerRow = 52
    /// The countdown on the page starts from the figure seen last time only if that was at most this
    /// many days ago (and at most this many days above today's figure).
    public static let countdownMaxGapDays = 30

    /// The expectancy for a sex token ("male" | "female" | anything else). Case- and whitespace-insensitive.
    public static func expectancyYears(sex: String) -> Double {
        switch sex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "male", "m":   return expectancyMaleYears
        case "female", "f": return expectancyFemaleYears
        default:            return expectancyOtherYears
        }
    }

    // MARK: - Dates

    /// Birth (start of its local day) + the expectancy: whole years by the calendar, the rest as days.
    public static func endDate(birth: Date, expectancyYears: Double, calendar: Calendar = .current) -> Date {
        let years = expectancyYears.isFinite ? max(0, expectancyYears) : 0
        let whole = Int(years.rounded(.down))
        let extraDays = Int(((years - Double(whole)) * daysPerYear).rounded())
        let start = calendar.startOfDay(for: birth)
        let afterYears = calendar.date(byAdding: .year, value: whole, to: start) ?? start
        return calendar.date(byAdding: .day, value: extraDays, to: afterYears) ?? afterYears
    }

    /// Calendar days from one local day to another (negative when `to` is earlier).
    public static func days(from: Date, to: Date, calendar: Calendar = .current) -> Int {
        let a = calendar.startOfDay(for: from)
        let b = calendar.startOfDay(for: to)
        return calendar.dateComponents([.day], from: a, to: b).day ?? 0
    }

    /// Days from birth to today, never negative.
    public static func daysLived(birth: Date, today: Date, calendar: Calendar = .current) -> Int {
        max(0, days(from: birth, to: today, calendar: calendar))
    }

    /// Days from today to the end date, clamped at 0.
    public static func daysRemaining(birth: Date, expectancyYears: Double, today: Date,
                                     calendar: Calendar = .current) -> Int {
        let end = endDate(birth: birth, expectancyYears: expectancyYears, calendar: calendar)
        return max(0, days(from: today, to: end, calendar: calendar))
    }

    /// Days from birth to the end date.
    public static func totalDays(birth: Date, expectancyYears: Double, calendar: Calendar = .current) -> Int {
        let end = endDate(birth: birth, expectancyYears: expectancyYears, calendar: calendar)
        return max(0, days(from: birth, to: end, calendar: calendar))
    }

    // MARK: - Weeks

    /// Whole weeks in the expectancy: ceil(total days / 7).
    public static func totalWeeks(totalDays: Int) -> Int {
        max(0, (totalDays + 6) / 7)
    }

    /// Completed weeks of life, capped at the total.
    public static func weeksLived(daysLived: Int, totalWeeks: Int) -> Int {
        min(max(0, daysLived) / 7, max(0, totalWeeks))
    }

    /// The 0-based index of the week in progress. Equal to `totalWeeks` once past the end (no dot is lit).
    public static func currentWeekIndex(daysLived: Int, totalWeeks: Int) -> Int {
        min(max(0, daysLived) / 7, max(0, totalWeeks))
    }

    // MARK: - Snapshot

    /// Everything the page shows, computed once.
    public struct Snapshot: Equatable, Sendable {
        public let expectancyYears: Double
        public let totalDays: Int
        public let daysLived: Int
        public let daysRemaining: Int
        public let totalWeeks: Int
        public let weeksLived: Int
        public let currentWeekIndex: Int

        public var weeksRemaining: Int { max(0, totalWeeks - weeksLived) }
        /// Share of the expectancy lived, 0…1.
        public var fractionLived: Double {
            totalDays > 0 ? min(1, Double(daysLived) / Double(totalDays)) : 1
        }
    }

    public static func snapshot(birth: Date, sex: String, today: Date,
                                calendar: Calendar = .current) -> Snapshot {
        let years = expectancyYears(sex: sex)
        let total = totalDays(birth: birth, expectancyYears: years, calendar: calendar)
        let lived = daysLived(birth: birth, today: today, calendar: calendar)
        let remaining = daysRemaining(birth: birth, expectancyYears: years, today: today, calendar: calendar)
        let weeks = totalWeeks(totalDays: total)
        return Snapshot(expectancyYears: years, totalDays: total, daysLived: lived, daysRemaining: remaining,
                        totalWeeks: weeks, weeksLived: weeksLived(daysLived: lived, totalWeeks: weeks),
                        currentWeekIndex: currentWeekIndex(daysLived: lived, totalWeeks: weeks))
    }

    // MARK: - The countdown's starting figure

    /// A `yyyy-MM-dd` day key as the start of that day in `calendar`, or nil when it does not parse.
    public static func date(fromDayKey key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else {
            return nil
        }
        var components = DateComponents()
        components.year = y
        components.month = m
        components.day = d
        guard let date = calendar.date(from: components) else { return nil }
        return calendar.startOfDay(for: date)
    }

    /// Where the remaining-days figure starts before it counts down to `target`: the figure seen last
    /// time, when it was seen at most `countdownMaxGapDays` ago and lies between `target` and
    /// `target + countdownMaxGapDays`. Otherwise (none stored, too old, or the inputs changed) `target + 1`.
    public static func countdownStart(target: Int, lastValue: Int?, lastDayKey: String?, todayKey: String,
                                      calendar: Calendar = .current) -> Int {
        guard let lastValue, let lastDayKey,
              let last = date(fromDayKey: lastDayKey, calendar: calendar),
              let now = date(fromDayKey: todayKey, calendar: calendar) else { return target + 1 }
        let gap = days(from: last, to: now, calendar: calendar)
        guard gap >= 0, gap <= countdownMaxGapDays,
              lastValue >= target, lastValue - target <= countdownMaxGapDays else { return target + 1 }
        return lastValue
    }
}

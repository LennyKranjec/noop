import XCTest
@testable import StrandAnalytics

/// Locks the life-in-weeks math: Destatis expectancies, calendar-day counting between local days,
/// remaining clamped at 0, the week counts and the countdown's starting figure. All dates are made up.
final class LifeInWeeksTests: XCTestCase {

    /// A fixed Gregorian calendar in a zone with daylight saving, so DST days are exercised.
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin") ?? TimeZone(secondsFromGMT: 3600)!
        return c
    }

    private func day(_ y: Int, _ m: Int, _ d: Int, hour: Int = 12) -> Date {
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = d
        comps.hour = hour
        return cal.date(from: comps)!
    }

    // MARK: - Expectancy

    func testExpectancyBySex() {
        XCTAssertEqual(LifeInWeeks.expectancyYears(sex: "male"), 79.1, accuracy: 1e-9)
        XCTAssertEqual(LifeInWeeks.expectancyYears(sex: "female"), 83.6, accuracy: 1e-9)
        XCTAssertEqual(LifeInWeeks.expectancyYears(sex: "nonbinary"), 81.35, accuracy: 1e-9)
        XCTAssertEqual(LifeInWeeks.expectancyYears(sex: ""), 81.35, accuracy: 1e-9)
        XCTAssertEqual(LifeInWeeks.expectancyYears(sex: " Female "), 83.6, accuracy: 1e-9)
        // The fallback is the mean of the two.
        XCTAssertEqual(LifeInWeeks.expectancyOtherYears,
                       (LifeInWeeks.expectancyMaleYears + LifeInWeeks.expectancyFemaleYears) / 2, accuracy: 1e-9)
    }

    // MARK: - Days

    func testBirthExactlyNDaysAgo() {
        let today = day(2026, 11, 20)
        for n in [0, 1, 7, 100, 365, 12_345] {
            let birth = cal.date(byAdding: .day, value: -n, to: today)!
            XCTAssertEqual(LifeInWeeks.daysLived(birth: birth, today: today, calendar: cal), n)
        }
    }

    func testTimeOfDayDoesNotMatter() {
        // Late evening birth, early morning today: still whole calendar days.
        let birth = day(1990, 3, 15, hour: 23)
        let today = day(1990, 3, 25, hour: 1)
        XCTAssertEqual(LifeInWeeks.daysLived(birth: birth, today: today, calendar: cal), 10)
    }

    func testAcrossDaylightSavingChange() {
        // 29 March 2026 is the spring-forward day in Berlin.
        XCTAssertEqual(LifeInWeeks.days(from: day(2026, 3, 28), to: day(2026, 3, 30), calendar: cal), 2)
    }

    func testRemainingPlusLivedIsTotal() {
        let birth = day(1988, 7, 4)
        let today = day(2026, 11, 20)
        for sex in ["male", "female", "nonbinary"] {
            let years = LifeInWeeks.expectancyYears(sex: sex)
            let lived = LifeInWeeks.daysLived(birth: birth, today: today, calendar: cal)
            let remaining = LifeInWeeks.daysRemaining(birth: birth, expectancyYears: years, today: today, calendar: cal)
            let total = LifeInWeeks.totalDays(birth: birth, expectancyYears: years, calendar: cal)
            XCTAssertEqual(lived + remaining, total, sex)
        }
    }

    func testEndDateWholeYearsAndFraction() {
        let birth = day(1990, 3, 15)
        // 80 whole years by the calendar, then 0.5 × 365.2425 = 182.62 → 183 days.
        let end = LifeInWeeks.endDate(birth: birth, expectancyYears: 80.5, calendar: cal)
        let afterYears = cal.date(byAdding: .year, value: 80, to: cal.startOfDay(for: birth))!
        XCTAssertEqual(LifeInWeeks.days(from: afterYears, to: end, calendar: cal), 183)
    }

    func testPastTheEndRemainingIsZero() {
        let birth = day(1900, 1, 1)
        let today = day(2026, 11, 20)
        XCTAssertEqual(LifeInWeeks.daysRemaining(birth: birth, expectancyYears: 79.1, today: today, calendar: cal), 0)
        let snap = LifeInWeeks.snapshot(birth: birth, sex: "male", today: today, calendar: cal)
        XCTAssertEqual(snap.daysRemaining, 0)
        XCTAssertEqual(snap.weeksLived, snap.totalWeeks)
        XCTAssertEqual(snap.weeksRemaining, 0)
        XCTAssertEqual(snap.currentWeekIndex, snap.totalWeeks)
        XCTAssertEqual(snap.fractionLived, 1, accuracy: 1e-9)
    }

    // MARK: - Weeks

    func testWeekCounts() {
        XCTAssertEqual(LifeInWeeks.totalWeeks(totalDays: 0), 0)
        XCTAssertEqual(LifeInWeeks.totalWeeks(totalDays: 7), 1)
        XCTAssertEqual(LifeInWeeks.totalWeeks(totalDays: 8), 2)
        XCTAssertEqual(LifeInWeeks.weeksLived(daysLived: 6, totalWeeks: 10), 0)
        XCTAssertEqual(LifeInWeeks.weeksLived(daysLived: 14, totalWeeks: 10), 2)
        XCTAssertEqual(LifeInWeeks.weeksLived(daysLived: 1_000, totalWeeks: 10), 10)
        XCTAssertEqual(LifeInWeeks.currentWeekIndex(daysLived: 0, totalWeeks: 10), 0)
        XCTAssertEqual(LifeInWeeks.currentWeekIndex(daysLived: 13, totalWeeks: 10), 1)
    }

    func testSnapshotIsConsistent() {
        let birth = day(1995, 9, 1)
        let today = day(2026, 11, 20)
        let snap = LifeInWeeks.snapshot(birth: birth, sex: "female", today: today, calendar: cal)
        XCTAssertEqual(snap.daysLived + snap.daysRemaining, snap.totalDays)
        XCTAssertEqual(snap.totalWeeks, (snap.totalDays + 6) / 7)
        XCTAssertEqual(snap.weeksLived, snap.daysLived / 7)
        XCTAssertEqual(snap.currentWeekIndex, snap.weeksLived)
        // About 83.6 years of 52.18 weeks: 4,300-odd dots, 83–84 rows of 52.
        XCTAssertTrue((4_300...4_400).contains(snap.totalWeeks), "\(snap.totalWeeks)")
    }

    // MARK: - Countdown start

    func testCountdownStartsFromLastSeenFigure() {
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: 20_001, lastDayKey: "2026-11-19",
                                                  todayKey: "2026-11-20", calendar: cal), 20_001)
        // Seen a week ago: counts down seven.
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: 20_007, lastDayKey: "2026-11-13",
                                                  todayKey: "2026-11-20", calendar: cal), 20_007)
        // Seen earlier today: no countdown.
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: 20_000, lastDayKey: "2026-11-20",
                                                  todayKey: "2026-11-20", calendar: cal), 20_000)
    }

    func testCountdownFallsBackToOneAbove() {
        // Nothing stored.
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: nil, lastDayKey: nil,
                                                  todayKey: "2026-11-20", calendar: cal), 20_001)
        // More than 30 days ago.
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: 20_040, lastDayKey: "2026-10-10",
                                                  todayKey: "2026-11-20", calendar: cal), 20_001)
        // The inputs changed (a figure below today's, or far above it).
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: 19_990, lastDayKey: "2026-11-19",
                                                  todayKey: "2026-11-20", calendar: cal), 20_001)
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: 21_600, lastDayKey: "2026-11-19",
                                                  todayKey: "2026-11-20", calendar: cal), 20_001)
        // An unreadable key.
        XCTAssertEqual(LifeInWeeks.countdownStart(target: 20_000, lastValue: 20_001, lastDayKey: "garbage",
                                                  todayKey: "2026-11-20", calendar: cal), 20_001)
    }
}

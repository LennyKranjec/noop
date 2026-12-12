import Foundation
import UserNotifications
import StrandAnalytics

// TreadmillTestSupport.swift — what the guided VO₂max test keeps between runs: how the gym treadmill shows its
// numbers, the heart rate of every stage of every test, and the opt-in Saturday reminder.

/// How the treadmill's display shows the incline. Most show percent grade; "5" means 5 m per 100 m.
enum TreadmillInclineUnit: String, CaseIterable, Identifiable {
    case percent, degrees, level
    var id: String { rawValue }
    var label: String {
        switch self {
        case .percent: return "Prozent (Standard)"
        case .degrees: return "Grad"
        case .level: return "Stufe = Prozent"
        }
    }
}

enum TreadmillSpeedUnit: String, CaseIterable, Identifiable {
    case kmh, mph
    var id: String { rawValue }
    var label: String { self == .kmh ? "km/h" : "mph" }
}

/// The stage heart rates of past tests, newest last. Small JSON in UserDefaults.
enum TreadmillTestHistory {
    static let key = "vo2max.treadmillTest.history.v1"
    static let keep = 104

    static func all(_ d: UserDefaults = .standard) -> [TreadmillTest.Log] {
        guard let data = d.data(forKey: key),
              let logs = try? JSONDecoder().decode([TreadmillTest.Log].self, from: data) else { return [] }
        return logs
    }

    static func append(_ log: TreadmillTest.Log, _ d: UserDefaults = .standard) {
        let logs = Array((all(d) + [log]).suffix(keep))
        if let data = try? JSONEncoder().encode(logs) { d.set(data, forKey: key) }
    }

    static func lastTestDate(_ d: UserDefaults = .standard) -> Date? { all(d).last?.at }
}

/// Saturday 9:00, unless this week already has a test. One-shot notices for the coming weeks, re-planned whenever
/// the test screen opens, a test ends, or (once a day) the app comes to the foreground.
enum TreadmillTestReminder {
    static let enabledKey = "vo2max.treadmillTest.saturdayReminder"
    static let weeksAhead = 12
    private static let idPrefix = "treadmill-test-saturday-"
    /// When the notices were last planned, so the foreground hook runs at most once a day.
    private static let plannedKey = "vo2max.treadmillTest.reminderPlannedAt"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Foreground hook: cheap, at most once per calendar day, and only when the reminder is on.
    static func replanIfDue(now: Date = Date()) {
        let d = UserDefaults.standard
        guard d.bool(forKey: enabledKey) else { return }
        if let last = d.object(forKey: plannedKey) as? Date, Calendar.current.isDate(last, inSameDayAs: now) { return }
        d.set(now, forKey: plannedKey)
        Task { await TreadmillTestReminder.refresh() }
    }

    static func refresh() async {
        let center = UNUserNotificationCenter.current()
        let ids = (0..<weeksAhead).map { idPrefix + String($0) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        guard isEnabled else { return }
        UserDefaults.standard.set(Date(), forKey: plannedKey)
        let status = await NotificationPermission.status()
        guard NotificationPermission.delivers(status) else { return }
        let calendar = Calendar.current
        let dates = TreadmillTest.reminderDates(now: Date(), lastTest: TreadmillTestHistory.lastTestDate(),
                                                weeks: weeksAhead, calendar: calendar)
        for (i, date) in dates.enumerated() where i < ids.count {
            let content = UNMutableNotificationContent()
            content.title = "VO₂max-Test"
            content.body = "Samstag: Zeit für den Laufband-Test. 25 Minuten gehen, Mehr → VO₂max-Test."
            content.sound = .default
            let when = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            let request = UNNotificationRequest(identifier: ids[i], content: content,
                                                trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: false))
            try? await center.add(request)
        }
    }
}

import Foundation
import UserNotifications
import StrandAnalytics

// CoachReminders.swift — reminders the coach sets from the chat (twin of Android's Reminder.kt).
//
// A reminder is a TIME, a REPEAT RULE and a SENTENCE OF CONTEXT: "22:00, daily, wind down". The coach
// creates or deletes one by writing a directive line in its reply, parsed by the package's
// `CoachDirectives` (the cross-platform contract):
//
//     [[reminder add 22:00 daily Wind down, you want eight hours]]
//     [[reminder del wind down]]
//
// The line is removed from the reply and replaced by a confirmation the APP writes from what the store
// actually did ("⏰ Reminder: 22:00 daily – Wind down"), never by the model's own claim. A garbled
// directive, a delete that matches nothing and a full store are all said out loud too.
//
// WHERE THEY LIVE. A small JSON file in Application Support beside the coach's memory file; device-local
// settings, not measurements. Delivery is local notifications at local wall-clock time.

/// One reminder.
struct CoachReminder: Codable, Identifiable, Equatable {
    let id: String
    let context: String
    /// Minutes since local midnight.
    let minuteOfDay: Int
    let repeats: ReminderRepeat
    /// 1 = Monday … 7 = Sunday; read only for `.weekly`.
    let weekday: Int
    let createdAt: Date

    /// "22:00": a clock time, not a formatted date.
    var timeLabel: String { String(format: "%02ld:%02ld", minuteOfDay / 60, minuteOfDay % 60) }

    var repeatLabel: String {
        switch repeats {
        case .daily: return String(localized: "daily")
        case .weekdays: return String(localized: "weekdays")
        case .weekends: return String(localized: "weekends")
        case .weekly: return String(localized: "weekly")
        }
    }
}

@MainActor
final class CoachReminderStore: ObservableObject {

    static let shared = CoachReminderStore()

    /// A coach that misreads a request must not be able to fill the notification tray.
    static let maxReminders = 20

    /// A line of the reply that the transcript draws as a confirmation chip.
    static let chipPrefix = "⏰ "

    @Published private(set) var items: [CoachReminder] = []

    private let url: URL

    init(directory: URL? = nil) {
        let base = directory
            ?? (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                             appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        url = base.appendingPathComponent("coach_reminders.json")
        items = (try? JSONDecoder().decode([CoachReminder].self, from: Data(contentsOf: url))) ?? []
    }

    // MARK: Store

    /// Add one. False when the store is full: the wearer's own reminders are never evicted for the coach's.
    @discardableResult
    func add(_ reminder: CoachReminder) -> Bool {
        guard items.count < Self.maxReminders else { return false }
        items.append(reminder)
        save()
        CoachReminderScheduler.schedule(reminder)
        return true
    }

    func remove(id: String) {
        guard let reminder = items.first(where: { $0.id == id }) else { return }
        items.removeAll { $0.id == id }
        save()
        CoachReminderScheduler.cancel(reminder)
    }

    func clear() {
        let all = items
        items = []
        save()
        all.forEach(CoachReminderScheduler.cancel)
    }

    /// The reminder a loose reference means ("the bedtime one", an id, "22:00"). Nil when nothing or
    /// more than one matches: a delete that guesses between two is worse than one that says so.
    func resolve(_ reference: String) -> CoachReminder? {
        let ref = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return nil }
        if let byId = items.first(where: { $0.id == ref }) { return byId }
        let lower = ref.lowercased()
        let byText = items.filter {
            let c = $0.context.lowercased()
            return c.contains(lower) || lower.contains(c)
        }
        if byText.count == 1 { return byText[0] }
        let byTime = items.filter { $0.timeLabel == ref }
        return byTime.count == 1 ? byTime[0] : nil
    }

    /// Re-register every reminder's notifications (after a permission grant, or on launch).
    func rescheduleAll() {
        items.forEach(CoachReminderScheduler.schedule)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Directives

    /// Carry out the reminder directives in a finished reply. Returns the reply without them, with one
    /// confirmation line per directive appended (drawn as a chip). Other `[[…]]` lines are left alone.
    func apply(reply: String) -> String {
        guard reply.contains("[[") else { return reply }
        var kept: [String] = []
        var bodies: [String] = []
        for line in reply.components(separatedBy: "\n") {
            let split = Self.extract(line)
            bodies += split.bodies
            if split.bodies.isEmpty {
                kept.append(line)
            } else if !split.rest.trimmingCharacters(in: .whitespaces).isEmpty {
                kept.append(split.rest)
            }
        }
        guard !bodies.isEmpty else { return reply }
        var confirmations: [String] = []
        var added = false
        for body in bodies {
            switch CoachDirectives.request(body) {
            case .add(let minute, let repeats, let context):
                let weekday = (Calendar.current.component(.weekday, from: Date()) + 5) % 7 + 1
                let reminder = CoachReminder(id: UUID().uuidString, context: context, minuteOfDay: minute,
                                             repeats: repeats, weekday: weekday, createdAt: Date())
                if add(reminder) {
                    added = true
                    confirmations.append(String(localized: "Reminder: \(reminder.timeLabel) \(reminder.repeatLabel) – \(reminder.context)"))
                } else {
                    confirmations.append(String(localized: "You already have \(Self.maxReminders) reminders, which is the limit. Delete one first."))
                }
            case .delete(let reference):
                if let match = resolve(reference) {
                    remove(id: match.id)
                    confirmations.append(String(localized: "Reminder deleted: \(match.timeLabel) – \(match.context)"))
                } else {
                    confirmations.append(String(localized: "No single reminder matches “\(reference)”, so nothing was deleted."))
                }
            case .unparsed:
                confirmations.append(String(localized: "The coach tried to change a reminder and got the format wrong, so nothing changed."))
            }
        }
        // The wearer asked for a reminder, so this is the moment to ask the OS (once; a no-op after).
        if added {
            Task { @MainActor in
                let status = await NotificationPermission.requestFromUserAction()
                if NotificationPermission.delivers(status) { CoachReminderStore.shared.rescheduleAll() }
            }
        }
        let text = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let chips = confirmations.map { Self.chipPrefix + $0 }.joined(separator: "\n")
        return text.isEmpty ? chips : text + "\n\n" + chips
    }

    /// A line's `[[reminder …]]` bodies, and the line without them.
    nonisolated static func extract(_ line: String) -> (rest: String, bodies: [String]) {
        var bodies: [String] = []
        var out = ""
        var rest = Substring(line)
        while let open = rest.range(of: "[[") {
            guard let close = rest.range(of: "]]", range: open.upperBound..<rest.endIndex) else { break }
            let body = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if isReminder(body) {
                out += rest[..<open.lowerBound]
                bodies.append(body)
            } else {
                out += rest[..<close.upperBound]
            }
            rest = rest[close.upperBound...]
        }
        out += rest
        return (out, bodies)
    }

    /// Whether a bracket body is a reminder directive (as opposed to a chart or memory line).
    nonisolated static func isReminder(_ body: String) -> Bool {
        body.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("reminder")
    }

    /// How the model is told about reminders, with the ones that exist so a delete can name one.
    func promptSection() -> String {
        var s = "REMINDERS. You can create and delete the user's reminders (local notifications on this "
        s += "phone) by writing ONE line exactly like these, on its own line:\n"
        s += "[[reminder add 22:00 daily Wind down, they want eight hours]]\n"
        s += "[[reminder del wind down]]\n"
        s += "The repeat is daily, weekdays, weekends or weekly; the time is 24-hour HH:MM; the text after "
        s += "it is what the notification says, so make it short and specific. Only do this when the user "
        s += "asks for a reminder or clearly agrees to one you offered — never on your own, and at most one "
        s += "per reply. The app confirms it under your reply, so do not claim it is set yourself.\n"
        if items.isEmpty {
            s += "They have no reminders set."
        } else {
            s += "Their current reminders:\n"
            for r in items {
                s += "- \(r.timeLabel) \(r.repeats.rawValue.lowercased()): \(r.context)\n"
            }
        }
        return s
    }
}

/// Local notifications for reminders: one repeating calendar trigger per weekday the rule fires on.
enum CoachReminderScheduler {

    private static func identifiers(_ reminder: CoachReminder) -> [String] {
        (1...7).map { "coach.reminder.\(reminder.id).\($0)" } + ["coach.reminder.\(reminder.id)"]
    }

    /// Apple weekdays (1 = Sunday … 7 = Saturday) the rule fires on; empty means every day.
    private static func appleWeekdays(_ reminder: CoachReminder) -> [Int] {
        switch reminder.repeats {
        case .daily: return []
        case .weekdays: return [2, 3, 4, 5, 6]
        case .weekends: return [7, 1]
        case .weekly: return [reminder.weekday % 7 + 1]   // Monday 1 → 2, Sunday 7 → 1
        }
    }

    static func schedule(_ reminder: CoachReminder) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers(reminder))
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Reminder")
        content.body = reminder.context
        content.sound = .default
        let days = appleWeekdays(reminder)
        var requests: [UNNotificationRequest] = []
        if days.isEmpty {
            var c = DateComponents()
            c.hour = reminder.minuteOfDay / 60
            c.minute = reminder.minuteOfDay % 60
            let trigger = UNCalendarNotificationTrigger(dateMatching: c, repeats: true)
            requests.append(UNNotificationRequest(identifier: "coach.reminder.\(reminder.id)",
                                                  content: content, trigger: trigger))
        } else {
            for day in days {
                var c = DateComponents()
                c.weekday = day
                c.hour = reminder.minuteOfDay / 60
                c.minute = reminder.minuteOfDay % 60
                let trigger = UNCalendarNotificationTrigger(dateMatching: c, repeats: true)
                requests.append(UNNotificationRequest(identifier: "coach.reminder.\(reminder.id).\(day)",
                                                      content: content, trigger: trigger))
            }
        }
        for request in requests { center.add(request) { _ in } }
    }

    static func cancel(_ reminder: CoachReminder) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers(reminder))
    }
}

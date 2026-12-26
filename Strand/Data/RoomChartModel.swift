import Foundation
import StrandAnalytics
import WhoopProtocol
import WhoopStore

// RoomChartModel.swift — the desk display's readings, ready to draw.
//
// Read from the app's own store and condensed off the main actor; the screens only draw. The sums, spans and
// scales are `RoomHistory`'s (StrandAnalytics), which has the tests.

extension Notification.Name {
    /// New readings or study phases from the desk display were stored.
    static let displayHistoryStored = Notification.Name("telos.displayHistoryStored")
}

/// How far back the room chart looks.
enum RoomRange: String, CaseIterable, Hashable, Sendable {
    case night, day, week, month, all

    var label: String {
        switch self {
        case .night: return String(localized: "Night")
        case .day: return "24 h"
        case .week: return String(localized: "7D")
        case .month: return String(localized: "30D")
        case .all: return String(localized: "All")
        }
    }

    /// The morning looks back on the night, the rest of the day on the last 24 hours.
    static func current(now: Date = Date(), calendar: Calendar = .current) -> RoomRange {
        calendar.component(.hour, from: now) < 12 ? .night : .day
    }
}

/// One of the four lines.
enum RoomLine: String, CaseIterable, Identifiable, Sendable {
    case co2, light, humidity, temperature

    var id: String { rawValue }

    var scale: RoomHistory.Scale {
        switch self {
        case .co2: return .co2
        case .light: return .light
        case .humidity: return .humidity
        case .temperature: return .temperature
        }
    }

    func value(_ point: RoomHistory.Point) -> Double? {
        switch self {
        case .co2: return point.co2
        case .light: return point.lux
        case .humidity: return point.humidity
        case .temperature: return point.temperatureC
        }
    }
}

struct RoomChartModel: Sendable {
    /// One line's unbroken stretches: time and height on the line's fixed scale (0…1).
    struct Stretch: Sendable {
        let times: [Int]
        let heights: [Double]
    }

    let range: RoomRange
    let start: Int
    let end: Int
    let bucket: Int
    let points: [RoomHistory.Point]
    /// The points' times, for the callout's nearest-point search.
    let dates: [Date]
    let lines: [RoomLine: [Stretch]]
    /// The highest CO₂ per condensed point; empty where every reading is drawn anyway.
    let co2Max: [Stretch]
    let studies: [RoomHistory.Span]
    let breaks: [RoomHistory.Span]
    /// Recorded sleep. Empty from 30 days on, where a night is a hair's width.
    let sleeps: [RoomHistory.Span]
    let co2: RoomHistory.CO2Summary?
    let studyDays: [RoomHistory.StudyDay]

    var isEmpty: Bool { points.isEmpty && studies.isEmpty }

    /// The point nearest `date`, unless that lies inside a gap.
    func point(near date: Date, nearestIndex: Int?) -> RoomHistory.Point? {
        guard let i = nearestIndex, points.indices.contains(i) else { return nil }
        let limit = Double(max(RoomHistory.maxGapSeconds, bucket))
        return abs(dates[i].timeIntervalSince(date)) <= limit ? points[i] : nil
    }

    func isAsleep(at ts: Int) -> Bool { sleeps.contains { $0.start <= ts && ts <= $0.end } }

    func isStudying(at ts: Int) -> Bool { studies.contains { $0.start <= ts && ts <= $0.end } }
}

@MainActor
enum RoomChartLoader {

    /// The newest reading, or nil when no display has ever delivered one.
    static func latest(repo: Repository) async -> DisplayRoomSample? {
        guard let store = await repo.storeHandle() else { return nil }
        return try? await store.latestDisplayRoom()
    }

    static func model(_ range: RoomRange, repo: Repository, now: Date = Date()) async -> RoomChartModel? {
        guard let store = await repo.storeHandle() else { return nil }
        let calendar = Calendar.current
        let nowTs = Int(now.timeIntervalSince1970)
        let start: Int, end: Int
        var night: RoomHistory.Span?
        var sleeps: [RoomHistory.Span] = []
        if range == .night || range == .day || range == .week {
            sleeps = await repo.allSleepSessions(days: range == .week ? 9 : 3)
                .map { RoomHistory.Span(start: $0.effectiveStartTs, end: $0.endTs) }
        }
        switch range {
        case .night:
            let found = RoomHistory.night(now: now, sleeps: sleeps, calendar: calendar)
            let window = RoomHistory.nightWindow(found, sleeps: sleeps, now: nowTs)
            night = found
            start = window.start
            end = window.end
        case .day:
            start = nowTs - 86_400
            end = nowTs
        case .week, .month:
            let days = range == .week ? 6 : 29
            let first = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now)) ?? now
            start = Int(first.timeIntervalSince1970)
            end = nowTs
        case .all:
            guard let first = try? await store.firstDisplayRoomTs() else { return nil }
            start = min(first, nowTs - 86_400)
            end = nowTs
        }
        guard let samples = try? await store.displayRoom(from: start, to: end),
              let phases = try? await store.displayPhases(from: start, to: end) else { return nil }
        let asleep = RoomHistory.sleepSpans(sleeps, from: start, to: end)
        let summed = night
        return await runUnescalated(priority: .userInitiated) {
            build(range, start: start, end: end, samples: samples, phases: phases, sleeps: asleep, night: summed,
                  calendar: calendar)
        }
    }

    /// `night` is what the CO₂ sentence speaks of when more than that is drawn.
    nonisolated static func build(_ range: RoomRange, start: Int, end: Int, samples: [DisplayRoomSample],
                                  phases: [DisplayPhase], sleeps: [RoomHistory.Span], night: RoomHistory.Span?,
                                  calendar: Calendar) -> RoomChartModel {
        let bucket = RoomHistory.bucketSeconds(span: end - start)
        let points = RoomHistory.points(samples, bucket: bucket, origin: start)
        func stretches(_ scale: RoomHistory.Scale,
                       _ value: (RoomHistory.Point) -> Double?) -> [RoomChartModel.Stretch] {
            RoomHistory.stretches(points, bucket: bucket, value: value).map { run in
                RoomChartModel.Stretch(times: run.map { $0.ts }, heights: run.map { scale.position($0.value) })
            }
        }
        var lines: [RoomLine: [RoomChartModel.Stretch]] = [:]
        for line in RoomLine.allCases { lines[line] = stretches(line.scale) { line.value($0) } }
        return RoomChartModel(
            range: range, start: start, end: end, bucket: bucket, points: points,
            dates: points.map { Date(timeIntervalSince1970: TimeInterval($0.ts)) },
            lines: lines,
            co2Max: bucket > DisplayHistory.roomStepSeconds ? stretches(.co2) { $0.co2Max } : [],
            studies: RoomHistory.spans(phases, kind: .study), breaks: RoomHistory.spans(phases, kind: .pause),
            sleeps: sleeps,
            co2: RoomHistory.co2Summary(night.map { n in samples.filter { $0.ts >= n.start && $0.ts <= n.end } } ?? samples),
            studyDays: RoomHistory.studyDays(phases, samples: samples, from: start, to: end, calendar: calendar))
    }
}

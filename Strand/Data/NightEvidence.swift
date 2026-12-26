import Foundation
import WhoopProtocol

// NightEvidence.swift — what the phone holds of last night, in minutes, for the screens that have no night.
//
// "Sync finished, but no sleep was found" left open whether anything had arrived at all. These three numbers
// answer it: heart rate, heartbeats and motion, each counted in minutes that carry at least one reading.

struct NightEvidence: Codable, Equatable {
    let day: String
    let hrMinutes: Int
    let rrMinutes: Int
    let motionMinutes: Int
    /// Minutes of it the strap's own events call "taken off". Optional: absent in figures stored before it.
    var offWristMinutes: Int?

    private static let storeKey = "sleep.nightEvidence.v1"

    /// Minutes of `window` (22:00 to 09:00, see `IntelligenceEngine.nightCoverageWindow`) with a reading.
    static func measure(day: String, hr: [HRSample], rr: [RRInterval], gravity: [GravitySample],
                        window: (start: Int, end: Int),
                        offWrist: [(start: Int, end: Int)] = []) -> NightEvidence {
        let off = offWrist.reduce(0) { $0 + max(0, min($1.end, window.end) - max($1.start, window.start)) }
        func minutes(_ stamps: some Sequence<Int>) -> Int {
            var seen = Set<Int>()
            for ts in stamps where ts >= window.start && ts < window.end { seen.insert(ts / 60) }
            return seen.count
        }
        return NightEvidence(day: day, hrMinutes: minutes(hr.lazy.map { $0.ts }),
                             rrMinutes: minutes(rr.lazy.map { $0.ts }),
                             motionMinutes: minutes(gravity.lazy.map { $0.ts }), offWristMinutes: off / 60)
    }

    func save(_ d: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        d.set(data, forKey: Self.storeKey)
    }

    /// The figures for `day`, or nil when that day has not been evaluated.
    static func load(day: String, _ d: UserDefaults = .standard) -> NightEvidence? {
        guard let data = d.data(forKey: storeKey),
              let stored = try? JSONDecoder().decode(NightEvidence.self, from: data), stored.day == day else { return nil }
        return stored
    }

    /// One plain sentence with the three figures.
    var text: String {
        var out = String(localized: "Stored for last night: heart rate \(Self.clock(hrMinutes)), heartbeats \(Self.clock(rrMinutes)), motion \(Self.clock(motionMinutes)) (hours:minutes).")
        if let off = offWristMinutes, off > 0 {
            out += " " + String(localized: "The strap reported itself taken off for \(Self.clock(off)).")
        }
        if let error = Self.saveError {
            out += " " + String(localized: "Saving the evaluation failed: \(error)")
        }
        return out
    }

    /// Why the last evaluation could not be saved, nil when it was.
    static var saveError: String? {
        get { UserDefaults.standard.string(forKey: "sleep.saveError.v1") }
        set { UserDefaults.standard.set(newValue, forKey: "sleep.saveError.v1") }
    }

    private static func clock(_ minutes: Int) -> String {
        "\(minutes / 60):" + String(format: "%02d", minutes % 60)
    }
}

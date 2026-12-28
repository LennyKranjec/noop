import Foundation
import WhoopProtocol

// SleepStager+HRNight.swift — the night, found in the heart rate, when the motion path found none.
//
// WHY. `detectSleep` starts from stillness in the gravity stream and only CONFIRMS with heart rate. The one
// fallback without motion (`hrOnlySessions`) ran only when the whole 54-hour read window held no gravity at
// all, so a strap that delivered motion for the day but not for the night lost the night outright although its
// heart rate showed it plainly. That fallback also anchors on the lowest tenth of the WHOLE window, so of two
// nights with different levels it can only see the lower one.
//
// This looks at ONE night, against its own low and the wearer's own waking level. It is asked only when the
// other paths have left the day without a night, and its session is marked `hrOnly`.
extension SleepStager {

    /// The search opens this long before the day's local midnight (18:00) and closes this long after it (14:00).
    static let hrNightOpensBeforeS = 6 * 3_600
    static let hrNightClosesAfterS = 14 * 3_600
    /// A night shorter than this is not claimed from heart rate alone.
    static let hrNightMinSpanS = 3 * 3_600
    /// Waking level minus the night's low, in bpm. Below it the two cannot be told apart, so nothing is claimed.
    static let hrNightMinContrastBpm = 8.0
    /// How far from the night's low towards the waking level still counts as asleep.
    static let hrNightBandShare = 0.40
    /// The second look, when the first finds no night: a heart rate that sinks all night long is inside the
    /// narrow band only for its last hours, and the night was lost although the waking level stood well above it.
    static let hrNightWideBandShare = 0.60
    static let hrNightWideBandMaxMult = 1.40
    static let hrNightWideMinContrastBpm = 14.0
    /// The band is at least this wide (the ordinary swing inside a night) and at most this share above the low.
    static let hrNightBandMinBpm = 6.0
    static let hrNightBandMaxMult = 1.25
    /// Half the width of the rolling median the band is read against, in minutes.
    static let hrNightSmoothHalfMin = 7
    /// Awake minutes, or minutes without heart rate, that may lie between two parts of the same night.
    static let hrNightBridgeMin = 45
    /// Share of the night's minutes that must carry heart rate.
    static let hrNightMinCoverage = 0.5
    /// From this share of minutes with heart rate on, the wrist events are not asked.
    static let hrNightTrustedCoverage = 0.8
    /// Heart rate must reach this far into the day before the night is judged (04:00): earlier it may still run.
    static let hrNightJudgedFromS = 4 * 3_600
    /// Waking minutes needed for the waking level (10:00–20:00 local).
    static let hrNightMinWakingMinutes = 60

    /// The night that ends on the local day starting at `dayStart`, from heart rate, or nil when there is none
    /// to be sure of.
    ///
    /// - Parameters:
    ///   - dayStart: the day's local midnight, unix seconds.
    ///   - hr: everything read for the day, the hours before the night included (they give the waking level).
    ///   - gravity: whatever motion there is; it only helps the staging.
    static func hrNightSession(dayStart: Int, hr: [HRSample], rr: [RRInterval], resp: [RespSample],
                               gravity: [GravitySample], tzOffsetSeconds: Int,
                               wristOff: [(start: Int, end: Int)] = [],
                               sleepHRBaseline: Double? = nil,
                               traceSink: ((String) -> Void)? = nil) -> SleepSession? {
        let hrS = hr.sorted { $0.ts < $1.ts }
        guard let p = hrNightRun(dayStart: dayStart, hr: hrS, tzOffsetSeconds: tzOffsetSeconds)
                ?? hrNightRun(dayStart: dayStart, hr: hrS, tzOffsetSeconds: tzOffsetSeconds,
                              bandShare: hrNightWideBandShare, bandMaxMult: hrNightWideBandMaxMult,
                              minContrastBpm: hrNightWideMinContrastBpm) else {
            traceSink?("hr-night: none")
            return nil
        }
        // THE PULSE OUTRANKS THE WRIST EVENTS HERE. A lost WRIST_ON makes a worn night look taken off, and this
        // night is already known to carry a pulse that fell clearly below the waking one and stayed there for
        // hours. Only where the pulse itself has holes do the events decide.
        let carried = hrCoverage(from: p.start, to: p.end, hr: hrS)
        guard offWristFraction(p, hr: hrS, wristOff: carried >= hrNightTrustedCoverage ? [] : wristOff)
                < maxOffWristSleepFraction else {
            traceSink?("hr-night: dropped gate=offWrist")
            return nil
        }
        let bounds = hrSettledBounds(p, hr: hrS, sleepHRBaseline: sleepHRBaseline)
        guard bounds.end - bounds.start >= hrNightMinSpanS else { return nil }
        let rrS = rr.sortedByTsStable()
        let grav = gravity.sorted { $0.ts < $1.ts }
        let stages = SleepStagerV2.stageSession(start: bounds.start, end: bounds.end, grav: grav,
                                                hr: hrS, rr: rrS, resp: resp.sorted { $0.ts < $1.ts })
        guard !stages.isEmpty else {
            traceSink?("hr-night: dropped gate=unstaged")
            return nil
        }
        traceSink?("hr-night: kept spanMin=\((bounds.end - bounds.start) / 60)")
        return SleepSession(start: bounds.start, end: bounds.end,
                            efficiency: efficiency(start: bounds.start, end: bounds.end, stages: stages),
                            stages: stages,
                            restingHR: sessionSleepRestingHR(start: bounds.start, end: bounds.end, hr: hrS,
                                                             stages: stages),
                            avgHRV: sessionAvgHRV(start: bounds.start, end: bounds.end, rr: rrS, stages: stages),
                            hrOnly: true)
    }

    /// Share of the minutes in `from..<to` that carry a heart rate.
    static func hrCoverage(from: Int, to: Int, hr: [HRSample]) -> Double {
        guard to - from >= 60 else { return 0 }
        var minutes = Set<Int>()
        for s in hr where s.bpm > 0 && s.ts >= from && s.ts < to { minutes.insert((s.ts - from) / 60) }
        return min(1, Double(minutes.count) / Double((to - from) / 60))
    }

    /// The night's span before trimming. `hr` must be sorted. Pure.
    static func hrNightRun(dayStart: Int, hr: [HRSample], tzOffsetSeconds: Int,
                           bandShare: Double = SleepStager.hrNightBandShare,
                           bandMaxMult: Double = SleepStager.hrNightBandMaxMult,
                           minContrastBpm: Double = SleepStager.hrNightMinContrastBpm) -> Period? {
        let from = dayStart - hrNightOpensBeforeS
        let to = dayStart + hrNightClosesAfterS
        guard let newest = hr.last?.ts, newest >= dayStart + hrNightJudgedFromS else { return nil }
        let minutes = (to - from) / 60
        var night: [[Double]] = Array(repeating: [], count: minutes)
        var waking: [Int: [Double]] = [:]
        for s in hr where s.bpm > 0 {
            if s.ts >= from, s.ts < to { night[(s.ts - from) / 60].append(Double(s.bpm)) }
            let local = s.ts + tzOffsetSeconds
            let hour = (((local % secondsPerDay) + secondsPerDay) % secondsPerDay) / 3_600
            if hour >= 10, hour < 20 { waking[s.ts / 60, default: []].append(Double(s.bpm)) }
        }
        let perMinute: [Double?] = night.map { $0.isEmpty ? nil : HRVAnalyzer.median($0) }
        let known = perMinute.compactMap { $0 }.sorted()
        guard known.count >= hrNightMinSpanS / 60, let low = percentileOfSorted(known, 0.10) else { return nil }
        // The waking level from the hours the wearer is surely up; without enough of them, the upper part of
        // the window itself.
        let awake: Double
        if waking.count >= hrNightMinWakingMinutes {
            awake = HRVAnalyzer.median(waking.values.map { HRVAnalyzer.median($0) })
        } else if let high = percentileOfSorted(known, 0.90) {
            awake = high
        } else {
            return nil
        }
        guard awake - low >= minContrastBpm else { return nil }
        let band = min(low * bandMaxMult, low + max(hrNightBandMinBpm, bandShare * (awake - low)))

        // Asleep minutes, on a rolling median: one stir or one spike does not end a night.
        let asleep: [Int] = perMinute.indices.filter { i in
            guard perMinute[i] != nil else { return false }
            let around = perMinute[max(0, i - hrNightSmoothHalfMin)...min(minutes - 1, i + hrNightSmoothHalfMin)]
                .compactMap { $0 }
            return HRVAnalyzer.median(around) <= band
        }
        var runs: [(first: Int, last: Int, count: Int)] = []
        for i in asleep {
            if let r = runs.last, i - r.last - 1 <= hrNightBridgeMin {
                runs[runs.count - 1] = (r.first, i, r.count + 1)
            } else {
                runs.append((i, i, 1))
            }
        }
        guard let best = runs.max(by: { $0.count < $1.count }) else { return nil }
        let run = Period(stage: "sleep", start: from + best.first * 60, end: from + (best.last + 1) * 60)
        let covered = perMinute[best.first...best.last].compactMap { $0 }.count
        guard run.end - run.start >= hrNightMinSpanS,
              // The night belongs to the day it ENDS on.
              run.end > dayStart,
              Double(covered) / Double(best.last - best.first + 1) >= hrNightMinCoverage,
              !isDaytimeCenter(run, tzOffsetSeconds: tzOffsetSeconds) else { return nil }
        return run
    }

    /// Whether `sessions` (those ending on the day) already hold a night, so the heart rate is not asked: at
    /// least `hrNightMinSpanS` in one night-time stretch.
    static func holdsNight(_ sessions: [SleepSession], tzOffsetSeconds: Int) -> Bool {
        let overnight = sessions.filter {
            !isDaytimeCenter(Period(stage: "sleep", start: $0.start, end: $0.end), tzOffsetSeconds: tzOffsetSeconds)
        }
        return overnight.reduce(0) { $0 + ($1.end - $1.start) } >= hrNightMinSpanS
    }
}

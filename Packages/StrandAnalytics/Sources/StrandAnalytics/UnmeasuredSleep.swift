import Foundation
import WhoopProtocol

// UnmeasuredSleep.swift — sleep the wearer confirmed but the strap did not (or not yet) deliver.
//
// A stager tiles its whole window, so hours without a single reading took the stage of the last epoch before
// them: a corrected night whose raw data had only arrived for the first hour came back as one hour of stages and
// seven hours of "light". Those hours now carry a stage of their own. They count as sleep, because the wearer
// said so by correcting the times, and they claim no stage. Once the readings arrive the night is staged again
// and the stretch disappears.
//
// Used for corrected and hand-added sleep only. A detected night is never touched.
public enum UnmeasuredSleep {

    /// The stage string of such a stretch.
    public static let stage = "unmeasured"

    /// A pause in the heart rate shorter than this is bridged by the stager, as before.
    public static let minGapS = 20 * 60

    /// A corrected night with a larger share than this unmeasured has no stage totals worth stating.
    public static let maxShareForStages = 0.25

    public static func isUnmeasured(_ stage: String) -> Bool { stage == Self.stage }

    /// Whether the stage minutes of a night with `unmeasuredMin` of its `asleepMin` unmeasured can be stated.
    public static func stagesKnown(unmeasuredMin: Double, asleepMin: Double) -> Bool {
        asleepMin > 0 && unmeasuredMin / asleepMin <= maxShareForStages
    }

    /// Stretches of `[start, end)` at least `minGapS` long without a heart rate. Pure; `hr` in any order.
    public static func gaps(start: Int, end: Int, hr: [HRSample]) -> [(start: Int, end: Int)] {
        guard end > start else { return [] }
        let stamps = hr.lazy.filter { $0.bpm > 0 && $0.ts >= start && $0.ts < end }.map(\.ts).sorted()
        var out: [(start: Int, end: Int)] = []
        var last = start
        for ts in stamps {
            if ts - last >= minGapS { out.append((last, ts)) }
            last = ts
        }
        if end - last >= minGapS { out.append((last, end)) }
        return out
    }

    /// `stages` over `[start, end)` with every gap taken out of whatever stage lay over it.
    public static func marking(_ stages: [StageSegment], start: Int, end: Int,
                               gaps: [(start: Int, end: Int)]) -> [StageSegment] {
        guard !gaps.isEmpty else { return stages }
        var out: [StageSegment] = []
        for s in stages.sorted(by: { $0.start < $1.start }) {
            var from = s.start
            for g in gaps where g.end > from && g.start < s.end {
                if g.start > from { out.append(StageSegment(start: from, end: g.start, stage: s.stage)) }
                from = max(from, g.end)
            }
            if from < s.end { out.append(StageSegment(start: from, end: s.end, stage: s.stage)) }
        }
        out += gaps.map { StageSegment(start: max($0.start, start), end: min($0.end, end), stage: stage) }
        return out.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
    }

    /// `stages` with everything `[start, end)` holds beyond them marked unmeasured. For a window that was
    /// corrected before anything arrived for it.
    public static func filling(_ stages: [StageSegment], start: Int, end: Int) -> [StageSegment] {
        let kept = stages.compactMap { s -> StageSegment? in
            let a = max(s.start, start), b = min(s.end, end)
            return b > a ? StageSegment(start: a, end: b, stage: s.stage) : nil
        }.sorted { $0.start < $1.start }
        var out: [StageSegment] = []
        var at = start
        for s in kept {
            if s.start > at { out.append(StageSegment(start: at, end: s.start, stage: stage)) }
            out.append(s)
            at = max(at, s.end)
        }
        if at < end { out.append(StageSegment(start: at, end: end, stage: stage)) }
        return out
    }
}

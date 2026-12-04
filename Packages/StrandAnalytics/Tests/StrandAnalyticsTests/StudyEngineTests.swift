import Foundation
import XCTest
@testable import StrandAnalytics

/// Pins for Learn's study engine: phase plans, the adaptive block, the daily guideline and its
/// calibration, the break suggestion and the study stats.
///
/// Every rule is tested AT its boundary as well as clearly either side of it, because the numbers
/// are the product: "fatigue >= 70" and "fatigue > 70" read the same on a slider and are different
/// rules. Inputs are whole numbers wherever possible so every expectation is exact by hand.
final class StudyEngineTests: XCTestCase {

    private let eps = 1e-9

    // MARK: - phases

    func testClassicPlanAlternatesAndTakesALongBreakAfterEveryFourthBlock() {
        let phases = StudyTimer.phases(mode: .classic, adaptiveWorkMinutes: 40, blocks: 5)
        XCTAssertEqual(phases, [
            StudyPhase(kind: .work, minutes: 25), StudyPhase(kind: .shortBreak, minutes: 5),
            StudyPhase(kind: .work, minutes: 25), StudyPhase(kind: .shortBreak, minutes: 5),
            StudyPhase(kind: .work, minutes: 25), StudyPhase(kind: .shortBreak, minutes: 5),
            StudyPhase(kind: .work, minutes: 25), StudyPhase(kind: .longBreak, minutes: 15),
            StudyPhase(kind: .work, minutes: 25),
        ])
    }

    func testFourClassicBlocksEndOnWorkWithNoTrailingLongBreak() {
        let phases = StudyTimer.phases(mode: .classic, adaptiveWorkMinutes: 25, blocks: 4)
        XCTAssertEqual(phases.count, 7)
        XCTAssertEqual(phases.last, StudyPhase(kind: .work, minutes: 25))
        XCTAssertFalse(phases.contains { $0.kind == .longBreak })
    }

    func testDeepPlanTakesALongBreakAfterEverySecondBlock() {
        let phases = StudyTimer.phases(mode: .deep, adaptiveWorkMinutes: 25, blocks: 4)
        XCTAssertEqual(phases, [
            StudyPhase(kind: .work, minutes: 50), StudyPhase(kind: .shortBreak, minutes: 10),
            StudyPhase(kind: .work, minutes: 50), StudyPhase(kind: .longBreak, minutes: 20),
            StudyPhase(kind: .work, minutes: 50), StudyPhase(kind: .shortBreak, minutes: 10),
            StudyPhase(kind: .work, minutes: 50),
        ])
    }

    func testAdaptivePlanUsesThePersonalLengthAndAFifthOfItAsBreak() {
        // 35 / 5 = 7 min break; long break 15 after the 4th block.
        let phases = StudyTimer.phases(mode: .adaptive, adaptiveWorkMinutes: 35, blocks: 5)
        XCTAssertEqual(phases, [
            StudyPhase(kind: .work, minutes: 35), StudyPhase(kind: .shortBreak, minutes: 7),
            StudyPhase(kind: .work, minutes: 35), StudyPhase(kind: .shortBreak, minutes: 7),
            StudyPhase(kind: .work, minutes: 35), StudyPhase(kind: .shortBreak, minutes: 7),
            StudyPhase(kind: .work, minutes: 35), StudyPhase(kind: .longBreak, minutes: 15),
            StudyPhase(kind: .work, minutes: 35),
        ])
    }

    func testAdaptiveBreakNeverDropsBelowFiveMinutes() {
        // 15 / 5 = 3, floored at 5. 50 / 5 = 10.
        let short = StudyTimer.phases(mode: .adaptive, adaptiveWorkMinutes: 15, blocks: 2)
        XCTAssertEqual(short, [StudyPhase(kind: .work, minutes: 15), StudyPhase(kind: .shortBreak, minutes: 5),
                               StudyPhase(kind: .work, minutes: 15)])
        let long = StudyTimer.phases(mode: .adaptive, adaptiveWorkMinutes: 50, blocks: 2)
        XCTAssertEqual(long, [StudyPhase(kind: .work, minutes: 50), StudyPhase(kind: .shortBreak, minutes: 10),
                              StudyPhase(kind: .work, minutes: 50)])
    }

    func testAdaptiveLengthIsClampedAndRoundedToFive() {
        XCTAssertEqual(StudyTimer.phases(mode: .adaptive, adaptiveWorkMinutes: 5, blocks: 1),
                       [StudyPhase(kind: .work, minutes: 15)])
        XCTAssertEqual(StudyTimer.phases(mode: .adaptive, adaptiveWorkMinutes: 90, blocks: 1),
                       [StudyPhase(kind: .work, minutes: 50)])
        // 22 / 5 = 4.4 -> 4 -> 20;  23 / 5 = 4.6 -> 5 -> 25.
        XCTAssertEqual(StudyTimer.phases(mode: .adaptive, adaptiveWorkMinutes: 22, blocks: 1),
                       [StudyPhase(kind: .work, minutes: 20)])
        XCTAssertEqual(StudyTimer.phases(mode: .adaptive, adaptiveWorkMinutes: 23, blocks: 1),
                       [StudyPhase(kind: .work, minutes: 25)])
    }

    func testOneBlockIsOneWorkPhaseAndFreeOrNoBlocksIsEmpty() {
        XCTAssertEqual(StudyTimer.phases(mode: .classic, adaptiveWorkMinutes: 25, blocks: 1),
                       [StudyPhase(kind: .work, minutes: 25)])
        XCTAssertEqual(StudyTimer.phases(mode: .free, adaptiveWorkMinutes: 25, blocks: 4), [])
        XCTAssertEqual(StudyTimer.phases(mode: .classic, adaptiveWorkMinutes: 25, blocks: 0), [])
        XCTAssertEqual(StudyTimer.phases(mode: .deep, adaptiveWorkMinutes: 25, blocks: -3), [])
    }

    // MARK: - adaptive length

    private func fb(fatigue: Int? = nil, focus: Int? = nil) -> StudyFeedback {
        StudyFeedback(fatigue: fatigue, focus: focus)
    }

    private func next(_ current: Int, _ recent: [StudyFeedback], extended: Bool = false) -> Int {
        StudyTimer.nextAdaptiveWorkMinutes(current: current, recent: recent, breaksExtendedOrSkipped: extended)
    }

    func testNoFeedbackLeavesTheLengthUnchanged() {
        XCTAssertEqual(next(30, []), 30)
        XCTAssertEqual(next(30, [], extended: true), 30)
    }

    func testFatigueSeventyShortensSixtyNineDoesNot() {
        XCTAssertEqual(next(30, [fb(fatigue: 70, focus: 4)]), 25)
        XCTAssertEqual(next(30, [fb(fatigue: 69, focus: 4)]), 30)
    }

    func testOnlyTheNewestFatigueCounts() {
        XCTAssertEqual(next(30, [fb(fatigue: 90, focus: 4), fb(fatigue: 20, focus: 4)]), 30)
    }

    func testTwoLowFocusRatingsInARowShorten() {
        XCTAssertEqual(next(30, [fb(fatigue: 20, focus: 3), fb(fatigue: 20, focus: 3)]), 25)
        // Focus 4 is not low.
        XCTAssertEqual(next(30, [fb(fatigue: 20, focus: 4), fb(fatigue: 20, focus: 3)]), 30)
        // One low rating alone is not enough.
        XCTAssertEqual(next(30, [fb(fatigue: 20, focus: 2)]), 30)
        // A missing focus answer is not a low one.
        XCTAssertEqual(next(30, [fb(fatigue: 20, focus: nil), fb(fatigue: 20, focus: 2)]), 30)
    }

    func testWorkingPastTheBellWithGoodFocusLengthens() {
        XCTAssertEqual(next(30, [fb(fatigue: 49, focus: 5)], extended: true), 35)
        // A missing fatigue answer does not block this rule.
        XCTAssertEqual(next(30, [fb(fatigue: nil, focus: 5)], extended: true), 35)
    }

    func testBehaviouralLengtheningBoundaries() {
        XCTAssertEqual(next(30, [fb(fatigue: 50, focus: 5)], extended: true), 30, "fatigue 50 is not < 50")
        XCTAssertEqual(next(30, [fb(fatigue: 20, focus: 4)], extended: true), 30, "focus 4 is not >= 5")
        XCTAssertEqual(next(30, [fb(fatigue: 20, focus: 5)], extended: false), 30, "needs the breaks extended")
        XCTAssertEqual(next(30, [fb(fatigue: 20, focus: nil)], extended: true), 30, "needs a focus answer")
    }

    func testThreeSteadySessionsLengthenWithoutTheBehaviouralSignal() {
        let steady = [fb(fatigue: 39, focus: 6), fb(fatigue: 10, focus: 7), fb(fatigue: 0, focus: 6)]
        XCTAssertEqual(next(30, steady), 35)
        // Older sessions before the newest three do not matter.
        XCTAssertEqual(next(30, [fb(fatigue: 99, focus: 1)] + steady), 35)
    }

    func testThreeSteadySessionsBoundaries() {
        XCTAssertEqual(next(30, [fb(fatigue: 40, focus: 6), fb(fatigue: 10, focus: 6), fb(fatigue: 10, focus: 6)]), 30,
                       "fatigue 40 is not < 40")
        XCTAssertEqual(next(30, [fb(fatigue: 10, focus: 5), fb(fatigue: 10, focus: 6), fb(fatigue: 10, focus: 6)]), 30,
                       "focus 5 is not >= 6")
        XCTAssertEqual(next(30, [fb(fatigue: 10, focus: 6), fb(fatigue: 10, focus: 6)]), 30, "needs three")
        XCTAssertEqual(next(30, [fb(fatigue: nil, focus: 6), fb(fatigue: 10, focus: 6), fb(fatigue: 10, focus: 6)]), 30,
                       "needs a fatigue answer on each")
    }

    func testAdaptiveLengthIsClampedAtBothEnds() {
        XCTAssertEqual(next(50, [fb(fatigue: 10, focus: 7)], extended: true), 50)
        XCTAssertEqual(next(45, [fb(fatigue: 10, focus: 7)], extended: true), 50)
        XCTAssertEqual(next(15, [fb(fatigue: 90, focus: 2)]), 15)
        XCTAssertEqual(next(20, [fb(fatigue: 90, focus: 2)]), 15)
    }

    func testAdaptiveLengthIsNormalisedEvenWhenUnchanged() {
        XCTAssertEqual(next(23, []), 25)
        XCTAssertEqual(next(100, []), 50)
        XCTAssertEqual(next(0, []), 15)
        // Normalised first, then one step: 33 -> 35 -> 30.
        XCTAssertEqual(next(33, [fb(fatigue: 80, focus: 4)]), 30)
    }

    // MARK: - budget

    private func budget(_ capacity: Double = 3, _ context: StudyDayContext = StudyDayContext(),
                        days: Int = 20) -> StudyBudget {
        StudyCapacity.budget(capacityHours: capacity, context: context, daysWithFeedback: days)
    }

    func testNoSignalsMeansTheFullCapacity() {
        let b = budget(3, StudyDayContext(studiedTodayMinutes: 0))
        XCTAssertEqual(b.capacityHours, 3, accuracy: eps)
        XCTAssertEqual(b.totalHours, 3, accuracy: eps)
        XCTAssertEqual(b.remainingHours, 3, accuracy: eps)
        XCTAssertEqual(b.factors, [])
        XCTAssertFalse(b.calibrating)
    }

    func testLastNightBoundaries() {
        let veryShort = budget(3, StudyDayContext(sleepLastNightHours: 4.9))
        XCTAssertEqual(veryShort.factors.map(\.multiplier), [0.6])
        XCTAssertEqual(veryShort.totalHours, 1.8, accuracy: eps)

        // Exactly 5 h is not < 5: the milder factor applies, and only it.
        let five = budget(3, StudyDayContext(sleepLastNightHours: 5))
        XCTAssertEqual(five.factors.map(\.multiplier), [0.75])
        XCTAssertEqual(five.totalHours, 2.25, accuracy: eps)

        let six = budget(3, StudyDayContext(sleepLastNightHours: 6))
        XCTAssertEqual(six.factors, [])
        XCTAssertEqual(six.totalHours, 3, accuracy: eps)
    }

    func testShortNightLabelMatchesTheScreen() {
        let b = budget(3, StudyDayContext(sleepLastNightHours: 5.4))
        XCTAssertEqual(b.factors, [StudyBudgetFactor(label: "Short night (5.4 h)", multiplier: 0.75)])
    }

    func testZeroSleepIsTreatedAsNoRecord() {
        XCTAssertEqual(budget(3, StudyDayContext(sleepLastNightHours: 0, sleepMean7Hours: 0)).factors, [])
    }

    func testWeekOfSleepBoundary() {
        XCTAssertEqual(budget(3, StudyDayContext(sleepMean7Hours: 6.4)).factors.map(\.multiplier), [0.85])
        XCTAssertEqual(budget(3, StudyDayContext(sleepMean7Hours: 6.5)).factors, [])
    }

    func testChargeBoundary() {
        XCTAssertEqual(budget(3, StudyDayContext(charge: 33)).factors,
                       [StudyBudgetFactor(label: "Low Charge (33)", multiplier: 0.85)])
        XCTAssertEqual(budget(3, StudyDayContext(charge: 34)).factors, [])
    }

    func testEffortBoundary() {
        XCTAssertEqual(budget(3, StudyDayContext(effortToday: 70)).factors.map(\.multiplier), [0.9])
        XCTAssertEqual(budget(3, StudyDayContext(effortToday: 69)).factors, [])
    }

    func testAllFactorsMultiply() {
        // 3 x 0.75 x 0.85 x 0.85 x 0.9 = 1.4630625; 60 min studied leaves 0.4630625.
        let context = StudyDayContext(sleepLastNightHours: 5.4, sleepMean7Hours: 6, charge: 30,
                                      effortToday: 75, studiedTodayMinutes: 60)
        let b = budget(3, context, days: 14)
        XCTAssertFalse(b.calibrating, "14 days with feedback ends calibration")
        XCTAssertEqual(b.factors.map(\.multiplier), [0.75, 0.85, 0.85, 0.9])
        XCTAssertEqual(b.totalHours, 1.4630625, accuracy: eps)
        XCTAssertEqual(b.remainingHours, 0.4630625, accuracy: eps)
    }

    func testDuringCalibrationOnlySleepReducesTheTotal() {
        // Same day, 13 days with feedback: Charge and Effort are not applied. 3 x 0.75 x 0.85 = 1.9125.
        let context = StudyDayContext(sleepLastNightHours: 5.4, sleepMean7Hours: 6, charge: 30,
                                      effortToday: 75, studiedTodayMinutes: 60)
        let b = budget(3, context, days: 13)
        XCTAssertTrue(b.calibrating)
        XCTAssertEqual(b.factors.map(\.multiplier), [0.75, 0.85])
        XCTAssertEqual(b.totalHours, 1.9125, accuracy: eps)
        XCTAssertEqual(b.remainingHours, 0.9125, accuracy: eps)

        let loadOnly = budget(3, StudyDayContext(charge: 10, effortToday: 95), days: 0)
        XCTAssertTrue(loadOnly.calibrating)
        XCTAssertEqual(loadOnly.factors, [])
        XCTAssertEqual(loadOnly.totalHours, 3, accuracy: eps)
    }

    func testRemainingNeverGoesNegative() {
        let b = budget(3, StudyDayContext(studiedTodayMinutes: 240))
        XCTAssertEqual(b.totalHours, 3, accuracy: eps)
        XCTAssertEqual(b.remainingHours, 0, accuracy: eps)
        XCTAssertEqual(budget(3, StudyDayContext(studiedTodayMinutes: 90)).remainingHours, 1.5, accuracy: eps)
    }

    func testCapacityIsClampedBeforeTheFactors() {
        let high = budget(10, StudyDayContext())
        XCTAssertEqual(high.capacityHours, 5, accuracy: eps)
        XCTAssertEqual(high.totalHours, 5, accuracy: eps)

        // 1 h is lifted to 1.5 h; then 1.5 x 0.6 = 0.9.
        let low = budget(1, StudyDayContext(sleepLastNightHours: 4))
        XCTAssertEqual(low.capacityHours, 1.5, accuracy: eps)
        XCTAssertEqual(low.totalHours, 0.9, accuracy: eps)

        XCTAssertEqual(budget(.nan, StudyDayContext()).capacityHours, StudyCapacity.startHours, accuracy: eps)
    }

    // MARK: - evidence and calibration

    func testDayWithoutFeedbackHasNoEvidence() {
        XCTAssertNil(StudyCapacity.dayEvidenceHours(sessions: []))
        XCTAssertNil(StudyCapacity.dayEvidenceHours(sessions: [(minutes: 60, feedback: nil)]))
    }

    func testGoodSessionsCountFullyOthersHalf() {
        // 60 min full = 1 h; 30 min half (fatigue 60) = 0.25 h; 45 min without feedback ignored.
        let hours = StudyCapacity.dayEvidenceHours(sessions: [
            (minutes: 60, feedback: StudyFeedback(fatigue: 59, focus: 5)),
            (minutes: 45, feedback: nil),
            (minutes: 30, feedback: StudyFeedback(fatigue: 60, focus: 7)),
        ])
        XCTAssertEqual(hours ?? -1, 1.25, accuracy: eps)
    }

    func testFocusFourCountsHalfAndMissingAnswersCountHalf() {
        let lowFocus = StudyCapacity.dayEvidenceHours(sessions: [(minutes: 60, feedback: StudyFeedback(fatigue: 10, focus: 4))])
        XCTAssertEqual(lowFocus ?? -1, 0.5, accuracy: eps)
        let noFatigue = StudyCapacity.dayEvidenceHours(sessions: [(minutes: 60, feedback: StudyFeedback(fatigue: nil, focus: 6))])
        XCTAssertEqual(noFatigue ?? -1, 0.5, accuracy: eps)
    }

    func testExhaustedEndOfDayTakesTwentyPercentOff() {
        // 1 h full + 0.25 h half + 0.25 h half (fatigue 80, the last) = 1.5 h; x 0.8 = 1.2 h.
        let hours = StudyCapacity.dayEvidenceHours(sessions: [
            (minutes: 60, feedback: StudyFeedback(fatigue: 20, focus: 6)),
            (minutes: 30, feedback: StudyFeedback(fatigue: 65, focus: 6)),
            (minutes: 45, feedback: nil),
            (minutes: 30, feedback: StudyFeedback(fatigue: 80, focus: 4)),
        ])
        XCTAssertEqual(hours ?? -1, 1.2, accuracy: eps)
    }

    func testEndOfDayPenaltyBoundaryAndOrder() {
        // Fatigue 75 on the last session: 0.5 h (half) x 0.8 = 0.4 h.
        let at75 = StudyCapacity.dayEvidenceHours(sessions: [(minutes: 60, feedback: StudyFeedback(fatigue: 75, focus: 6))])
        XCTAssertEqual(at75 ?? -1, 0.4, accuracy: eps)
        let at74 = StudyCapacity.dayEvidenceHours(sessions: [(minutes: 60, feedback: StudyFeedback(fatigue: 74, focus: 6))])
        XCTAssertEqual(at74 ?? -1, 0.5, accuracy: eps)

        // An exhausted EARLIER session does not trigger it: 0.5 + 1 = 1.5 h, no penalty.
        let earlier = StudyCapacity.dayEvidenceHours(sessions: [
            (minutes: 60, feedback: StudyFeedback(fatigue: 90, focus: 6)),
            (minutes: 60, feedback: StudyFeedback(fatigue: 20, focus: 6)),
        ])
        XCTAssertEqual(earlier ?? -1, 1.5, accuracy: eps)

        // The last session given carries no feedback: nothing is known about how the day ended.
        let lastUnanswered = StudyCapacity.dayEvidenceHours(sessions: [
            (minutes: 60, feedback: StudyFeedback(fatigue: 90, focus: 6)),
            (minutes: 30, feedback: nil),
        ])
        XCTAssertEqual(lastUnanswered ?? -1, 0.5, accuracy: eps)
    }

    func testCapacityMovesTwentyPercentTowardTheEvidence() {
        XCTAssertEqual(StudyCapacity.updated(capacityHours: 3, evidenceHours: 4), 3.2, accuracy: eps)
        XCTAssertEqual(StudyCapacity.updated(capacityHours: 3, evidenceHours: 1), 2.6, accuracy: eps)
        XCTAssertEqual(StudyCapacity.updated(capacityHours: 2.5, evidenceHours: 1.2), 2.24, accuracy: eps)
        XCTAssertEqual(StudyCapacity.updated(capacityHours: 3, evidenceHours: 3), 3, accuracy: eps)
    }

    func testCapacityIsClampedBothWays() {
        // 4.9 + 0.2 x (10 - 4.9) = 5.92 -> 5.  1.6 + 0.2 x (0 - 1.6) = 1.28 -> 1.5.
        XCTAssertEqual(StudyCapacity.updated(capacityHours: 4.9, evidenceHours: 10), 5, accuracy: eps)
        XCTAssertEqual(StudyCapacity.updated(capacityHours: 1.6, evidenceHours: 0), 1.5, accuracy: eps)
        XCTAssertEqual(StudyCapacity.updated(capacityHours: 3, evidenceHours: .nan), 3, accuracy: eps)
    }

    // MARK: - RMSSD

    /// `count` intervals alternating `a`, `b`, `a`, ...
    private func alternating(_ a: Double, _ b: Double, count: Int) -> [Double] {
        (0..<count).map { $0 % 2 == 0 ? a : b }
    }

    func testRmssdOfACleanSeries() {
        // Every successive difference is 50 ms, so RMSSD = 50.
        XCTAssertEqual(StudyPhysiology.cleanRmssd(rrMs: alternating(800, 850, count: 20)) ?? -1, 50, accuracy: eps)
    }

    func testRmssdNeedsTwentyCleanIntervals() {
        XCTAssertNil(StudyPhysiology.cleanRmssd(rrMs: alternating(800, 850, count: 19)))
        XCTAssertNil(StudyPhysiology.cleanRmssd(rrMs: []))
        // 19 clean plus one implausible is still 19.
        XCTAssertNil(StudyPhysiology.cleanRmssd(rrMs: alternating(800, 850, count: 19) + [2500]))
    }

    func testImplausibleBeatsAreDroppedAndRangeEndsKept() {
        // The trailing 2500 and leading 250 drop; 20 clean 800/850 beats remain.
        let rr: [Double] = [250] + alternating(800, 850, count: 20) + [2500]
        XCTAssertEqual(StudyPhysiology.cleanRmssd(rrMs: rr) ?? -1, 50, accuracy: eps)
        XCTAssertEqual(StudyPhysiology.cleanRmssd(rrMs: Array(repeating: 300, count: 20)) ?? -1, 0, accuracy: eps)
        XCTAssertEqual(StudyPhysiology.cleanRmssd(rrMs: Array(repeating: 2000, count: 20)) ?? -1, 0, accuracy: eps)
    }

    func testTwentyPercentChangeIsKeptMoreIsDropped() {
        // 1000 -> 1200 is exactly 20 % of 1000; 1200 -> 1000 is 16.7 % of 1200. All kept: RMSSD 200.
        XCTAssertEqual(StudyPhysiology.cleanRmssd(rrMs: alternating(1000, 1200, count: 20)) ?? -1, 200, accuracy: eps)
        // 1000 -> 1201 is over 20 %: every 1201 drops, only 10 beats remain.
        XCTAssertNil(StudyPhysiology.cleanRmssd(rrMs: alternating(1000, 1201, count: 20)))
    }

    func testEctopicBeatAndTheOneAfterItDropWithoutADifferenceAcrossTheGap() {
        // 30 beats of 800/840 (5 % steps); index 15 (an 840) replaced by 500. Index 15 drops (300 > 160),
        // index 16 (800) drops against it (300 > 100), index 17 (840 vs 800) is kept. 28 clean beats,
        // 26 neighbour differences, each 40 ms: RMSSD 40.
        var rr = alternating(800, 840, count: 30)
        rr[15] = 500
        XCTAssertEqual(StudyPhysiology.cleanRmssd(rrMs: rr) ?? -1, 40, accuracy: eps)
    }

    // MARK: - break suggestion

    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func at(_ secondsAgo: Double) -> Date { now.addingTimeInterval(-secondsAgo) }

    private func hrSamples(_ bpms: [Int], secondsAgo: [Double]) -> [StudyVitalSample] {
        zip(bpms, secondsAgo).map { StudyVitalSample(at: at($0.1), bpm: $0.0, rmssd: nil) }
    }

    private func rmssdSamples(_ values: [Double], secondsAgo: [Double]) -> [StudyVitalSample] {
        zip(values, secondsAgo).map { StudyVitalSample(at: at($0.1), bpm: nil, rmssd: $0.0) }
    }

    private func suggest(_ samples: [StudyVitalSample], elapsedMinutes: Double = 20, restingHr: Double? = 60,
                         baseline: Double? = 50, already: Bool = false) -> StudyBreakSuggestion? {
        StudyPhysiology.suggestion(samples: samples, blockStart: at(elapsedMinutes * 60), now: now,
                                   restingHr: restingHr, baselineRmssd: baseline,
                                   alreadySuggestedThisBlock: already)
    }

    /// Five samples in the last 5 min, all at 80 bpm (resting 60, limit 75).
    private var highHr: [StudyVitalSample] { hrSamples([80, 80, 80, 80, 80], secondsAgo: [270, 210, 150, 90, 30]) }

    func testSustainedHighHeartRateSuggestsABreak() {
        XCTAssertEqual(suggest(highHr), .heartRateHigh)
    }

    func testHeartRateMustBeMoreThanFifteenAboveRestingInEverySample() {
        XCTAssertNil(suggest(hrSamples([80, 80, 75, 80, 80], secondsAgo: [270, 210, 150, 90, 30])), "75 is not > 75")
        XCTAssertEqual(suggest(hrSamples([76, 76, 76, 76], secondsAgo: [240, 180, 120, 60])), .heartRateHigh)
    }

    func testHeartRateRuleNeedsFourSamplesInTheWindow() {
        XCTAssertNil(suggest(hrSamples([80, 80, 80], secondsAgo: [240, 120, 30])))
        // A sample exactly 5 min ago is inside the window; one older than that is not, and samples
        // without a bpm do not count.
        let edge = hrSamples([80, 80, 80, 80], secondsAgo: [300, 200, 100, 10])
        XCTAssertEqual(suggest(edge), .heartRateHigh)
        let tooOld = hrSamples([80, 80, 80, 80], secondsAgo: [301, 200, 100, 10])
            + [StudyVitalSample(at: at(50), bpm: nil, rmssd: 20)]
        XCTAssertNil(suggest(tooOld, baseline: nil))
        // An old low reading outside the window does not veto it.
        XCTAssertEqual(suggest(highHr + hrSamples([60], secondsAgo: [400])), .heartRateHigh)
    }

    func testGuardsSilenceTheSuggestion() {
        XCTAssertNil(suggest(highHr, already: true), "at most once per block")
        XCTAssertNil(suggest(highHr, elapsedMinutes: 14.99), "not before 15 min")
        XCTAssertEqual(suggest(highHr, elapsedMinutes: 15), .heartRateHigh, "15 min exactly is enough")
        XCTAssertNil(suggest(highHr, restingHr: nil), "no resting HR disables the HR rule")
    }

    /// Recent window [now-5 min, now] and the one before [now-10 min, now-5 min), three samples each.
    private func lowRmssd(recent: [Double], older: [Double]) -> [StudyVitalSample] {
        rmssdSamples(recent, secondsAgo: [240, 150, 60]) + rmssdSamples(older, secondsAgo: [540, 450, 360])
    }

    func testLowRmssdInTwoWindowsSuggestsABreak() {
        // Baseline 50 -> limit 35. Both window means 30.
        XCTAssertEqual(suggest(lowRmssd(recent: [30, 30, 30], older: [30, 30, 30])), .rmssdLow)
        // Means: recent (20 + 30 + 40) / 3 = 30, older (34 + 34 + 34) / 3 = 34.
        XCTAssertEqual(suggest(lowRmssd(recent: [20, 30, 40], older: [34, 34, 34])), .rmssdLow)
    }

    func testRmssdRuleBoundaries() {
        XCTAssertNil(suggest(lowRmssd(recent: [35, 35, 35], older: [30, 30, 30])), "35 is not below 35")
        XCTAssertNil(suggest(lowRmssd(recent: [30, 30, 30], older: [35, 35, 35])), "both windows must be low")
        XCTAssertNil(suggest(lowRmssd(recent: [30, 30, 30], older: [30, 30, 30]), baseline: nil))
        XCTAssertNil(suggest(lowRmssd(recent: [30, 30, 30], older: [30, 30, 30]), already: true))
        XCTAssertNil(suggest(lowRmssd(recent: [30, 30, 30], older: [30, 30, 30]), elapsedMinutes: 14))
    }

    func testRmssdWindowsNeedThreeSamplesEachAndSplitAtFiveMinutes() {
        let olderTwo = rmssdSamples([30, 30, 30], secondsAgo: [240, 150, 60]) + rmssdSamples([30, 30], secondsAgo: [540, 450])
        XCTAssertNil(suggest(olderTwo))
        // A sample exactly 5 min ago belongs to the recent window only: here it makes the recent
        // window's third sample, while the older window gets its three from 550, 450 and 350.
        let split = rmssdSamples([30, 30, 30], secondsAgo: [300, 200, 100]) + rmssdSamples([30, 30, 30], secondsAgo: [550, 450, 350])
        XCTAssertEqual(suggest(split), .rmssdLow)
        // Moving that sample 1 s older puts it in the older window, leaving the recent one with two.
        let moved = rmssdSamples([30, 30, 30], secondsAgo: [301, 200, 100]) + rmssdSamples([30, 30], secondsAgo: [550, 450])
        XCTAssertNil(suggest(moved))
    }

    func testHeartRateIsReportedWhenBothRulesHold() {
        let both = highHr + lowRmssd(recent: [30, 30, 30], older: [30, 30, 30])
        XCTAssertEqual(suggest(both), .heartRateHigh)
        XCTAssertEqual(suggest(both, restingHr: nil), .rmssdLow)
    }

    func testFutureSamplesAreIgnored() {
        let future = hrSamples([80, 80, 80, 80], secondsAgo: [-10, -20, -30, -40])
        XCTAssertNil(suggest(future))
    }

    func testSummaryMeansSkipMissingReadings() {
        let samples = [
            StudyVitalSample(at: at(90), bpm: 60, rmssd: nil),
            StudyVitalSample(at: at(60), bpm: 70, rmssd: 40),
            StudyVitalSample(at: at(30), bpm: nil, rmssd: 50),
        ]
        let s = StudyPhysiology.summary(samples)
        XCTAssertEqual(s.meanBpm ?? -1, 65, accuracy: eps)
        XCTAssertEqual(s.meanRmssd ?? -1, 45, accuracy: eps)

        let empty = StudyPhysiology.summary([])
        XCTAssertNil(empty.meanBpm)
        XCTAssertNil(empty.meanRmssd)
    }

    // MARK: - stats

    func testWeeklyMinutesAcrossAMonthBoundary() {
        // Today Wed 2026-12-02. Weeks (Mon-Sun): Nov 16-22, Nov 23-29, Nov 30-Dec 6.
        let minutes: [String: Double] = [
            "2026-11-15": 999,   // Sunday before the first week: excluded
            "2026-11-16": 30, "2026-11-22": 20,                       // 50
            "2026-11-23": 40, "2026-11-29": 15,                       // 55
            "2026-11-30": 25, "2026-12-01": 35, "2026-12-02": 10,     // 70
            "2026-12-07": 500,   // the Monday after: excluded
            "not-a-day": 100,
        ]
        let weeks = StudyStats.weeklyMinutes(minutesByDay: minutes, today: "2026-12-02", weeks: 3)
        XCTAssertEqual(weeks.count, 3)
        XCTAssertEqual(weeks[0], 50, accuracy: eps)
        XCTAssertEqual(weeks[1], 55, accuracy: eps)
        XCTAssertEqual(weeks[2], 70, accuracy: eps)
    }

    func testWeeklyMinutesAcrossAYearBoundaryOnASunday() {
        // Today Sun 2027-01-03, the last day of the week Mon 2026-12-28 ... Sun 2027-01-03.
        let minutes: [String: Double] = ["2026-12-27": 5, "2026-12-28": 20, "2027-01-01": 10, "2027-01-03": 1]
        let weeks = StudyStats.weeklyMinutes(minutesByDay: minutes, today: "2027-01-03", weeks: 2)
        XCTAssertEqual(weeks.count, 2)
        XCTAssertEqual(weeks[0], 5, accuracy: eps)
        XCTAssertEqual(weeks[1], 31, accuracy: eps)
    }

    func testWeeklyMinutesOnAMondayStartsAFreshWeek() {
        let minutes: [String: Double] = ["2026-11-29": 40, "2026-11-30": 25]
        let weeks = StudyStats.weeklyMinutes(minutesByDay: minutes, today: "2026-11-30", weeks: 2)
        XCTAssertEqual(weeks.count, 2)
        XCTAssertEqual(weeks[0], 40, accuracy: eps)
        XCTAssertEqual(weeks[1], 25, accuracy: eps)
    }

    func testWeeklyMinutesDegenerateInputs() {
        XCTAssertEqual(StudyStats.weeklyMinutes(minutesByDay: ["2026-12-02": 10], today: "2026-12-02", weeks: 0), [])
        XCTAssertEqual(StudyStats.weeklyMinutes(minutesByDay: ["2026-12-02": 10], today: "garbage", weeks: 2), [0, 0])
    }

    /// Today Wed 2026-12-02 below the threshold; a three-day run Sun 11-29 ... Tue 12-01 (11-30 at
    /// exactly 25); 11-28 below; an older five-day run 10-30 ... 11-03 across a month boundary.
    private let history: [String: Double] = [
        "2026-12-02": 10,
        "2026-12-01": 30, "2026-11-30": 25, "2026-11-29": 60,
        "2026-11-28": 24,
        "2026-11-27": 100,
        "2026-10-30": 30, "2026-10-31": 30, "2026-11-01": 30, "2026-11-02": 30, "2026-11-03": 30,
    ]

    func testStreakCountsFromYesterdayWhileTodayIsBelowTheThreshold() {
        XCTAssertEqual(StudyStats.streakDays(minutesByDay: history, today: "2026-12-02"), 3)
    }

    func testStreakIncludesTodayOnceItReachesTheThreshold() {
        var h = history
        h["2026-12-02"] = 25
        XCTAssertEqual(StudyStats.streakDays(minutesByDay: h, today: "2026-12-02"), 4)
    }

    func testStreakBreaksOnAMissingDay() {
        var h = history
        h["2026-11-30"] = nil
        XCTAssertEqual(StudyStats.streakDays(minutesByDay: h, today: "2026-12-02"), 1)
        // Today and yesterday both short: no streak.
        h["2026-12-01"] = 5
        XCTAssertEqual(StudyStats.streakDays(minutesByDay: h, today: "2026-12-02"), 0)
    }

    func testStreakWithACustomThreshold() {
        // At 30 min: 12-01 (30) counts, 11-30 (25) does not.
        XCTAssertEqual(StudyStats.streakDays(minutesByDay: history, today: "2026-12-02", thresholdMinutes: 30), 1)
        XCTAssertEqual(StudyStats.streakDays(minutesByDay: history, today: "bad"), 0)
    }

    func testBestStreakFindsTheLongestRunAnywhere() {
        XCTAssertEqual(StudyStats.bestStreakDays(minutesByDay: history), 5)
        // At 31 min only single days remain (11-29 and 11-27, with 11-28 between them).
        XCTAssertEqual(StudyStats.bestStreakDays(minutesByDay: history, thresholdMinutes: 31), 1)
        XCTAssertEqual(StudyStats.bestStreakDays(minutesByDay: [:]), 0)
    }
}

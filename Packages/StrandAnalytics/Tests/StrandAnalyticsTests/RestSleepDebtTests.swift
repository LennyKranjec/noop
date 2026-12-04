import XCTest
@testable import StrandAnalytics

/// Sleep debt (owner, 2026-12): a short night raises the next night's need, and the hours decide Rest.
final class RestSleepDebtTests: XCTestCase {
    private typealias Rest = AnalyticsEngine.Rest

    func testAShortNightCarriesHalfItsShortfallIntoTheNext() {
        let debt = Rest.debtHoursByDay(sleptHoursByDay: ["2026-12-02": 2, "2026-12-03": 8, "2026-12-04": 8],
                                       baseNeedHours: 8)
        XCTAssertEqual(debt["2026-12-02"] ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(debt["2026-12-03"] ?? -1, 3, accuracy: 1e-9)     // half of six hours short
        XCTAssertEqual(debt["2026-12-04"] ?? -1, 1.5, accuracy: 1e-9)   // eight against eleven: half of three
    }

    func testALongNightPaysTheDebtBack() {
        let debt = Rest.debtHoursByDay(sleptHoursByDay: ["2026-12-02": 2, "2026-12-03": 11.5, "2026-12-04": 8],
                                       baseNeedHours: 8)
        XCTAssertEqual(debt["2026-12-04"] ?? -1, 0, accuracy: 1e-9)
    }

    func testDebtIsCappedAndAGapHalvesIt() {
        let debt = Rest.debtHoursByDay(sleptHoursByDay: ["2026-12-01": 0.5, "2026-12-02": 0.5, "2026-12-04": 8],
                                       baseNeedHours: 8)
        XCTAssertEqual(debt["2026-12-02"] ?? -1, Rest.maxDebtHours, accuracy: 1e-9)
        // The 2nd leaves 3 h (capped); the unrecorded 3rd halves it to 1.5 going into the 4th.
        XCTAssertEqual(debt["2026-12-04"] ?? -1, 1.5, accuracy: 1e-9)
    }

    func testMonthAndYearBoundariesAreConsecutive() {
        let debt = Rest.debtHoursByDay(sleptHoursByDay: ["2026-12-31": 4, "2027-01-01": 8], baseNeedHours: 8)
        XCTAssertEqual(debt["2027-01-01"] ?? -1, 2, accuracy: 1e-9)
    }

    /// The owner's two nights: two hours read about WHOOP's 20, and a full night after it no longer reads 90.
    func testTwoHoursReadsLowAndTheNightAfterCarriesTheDebt() {
        func rest(_ hours: Double, need: Double) -> Double {
            Rest.composite(tstSeconds: hours * 3600, inBedSeconds: hours * 3600 / 0.9, efficiency: 0.9,
                           restorativeSeconds: hours * 0.45 * 3600, needHours: need, consistency: 0.3,
                           deepSeconds: hours * 0.15 * 3600)
        }
        XCTAssertLessThan(rest(2, need: 8), 26)
        XCTAssertLessThan(rest(8, need: 11), 72)
        XCTAssertGreaterThan(rest(8, need: 8), 90)
    }

    func testRecordedDebtRaisesTheDisplayNeed() throws {
        let suite = "RestSleepDebtTests.\(UUID().uuidString)"
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        Rest.recordEngineInputs(needHours: 8, consistency: nil, defaults: d)
        Rest.recordEngineDebt(["2026-12-03": 3], defaults: d)
        XCTAssertEqual(Rest.engineNeedHours(day: "2026-12-03", d), 11, accuracy: 1e-9)
        XCTAssertEqual(Rest.engineNeedHours(day: "2026-12-04", d), 8, accuracy: 1e-9)
    }
}

import XCTest
@testable import StrandDesign

/// A tap on the water widget: shown at once, never lost, never counted twice, whatever the app is doing.
final class WaterTapLedgerTests: XCTestCase {

    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()
    private let day = "2026-01-05"

    private func at(_ hour: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 1, day: 5, hour: hour))!
    }

    private func tap(_ id: String, _ ml: Int = 250, hour: Int = 9, day: String? = nil) -> WaterTap {
        WaterTap(id: id, day: day ?? self.day, ml: ml, at: at(hour))
    }

    private func shown(_ queue: [WaterTap], ml: Int, windows: [Int] = [], applied: [String],
                       publishedDay: String? = nil) -> (ml: Int, windows: [Int]) {
        WaterTapLedger.shown(day: day, queue: queue, publishedDay: publishedDay ?? day, publishedMl: ml,
                             publishedWindows: windows, applied: applied, calendar: calendar)
    }

    /// The reported fault: the second tap seemed to do nothing while the app was taking it over.
    func testTheFigureNeverMovesWhileTheAppTakesATapOver() {
        let queue = [tap("a")]
        // Tapped, and written to the log but not published: the published figures are the same.
        XCTAssertEqual(shown(queue, ml: 500, applied: []).ml, 750)
        // Published: the total holds it now, and says so.
        XCTAssertEqual(shown(queue, ml: 750, applied: ["a"]).ml, 750)
        // The widget pruned it with the next tap.
        XCTAssertEqual(shown([], ml: 750, applied: ["a"]).ml, 750)
    }

    func testEveryTapCountsOnceHoweverTheTwoSidesInterleave() {
        var queue: [WaterTap] = []
        var applied: [String] = []
        var total = 0
        for (i, id) in ["a", "b", "c", "d"].enumerated() {
            queue = WaterTapLedger.enqueuing(tap(id), onto: queue, applied: applied)
            XCTAssertEqual(shown(queue, ml: total, applied: applied).ml, (i + 1) * 250)
            // The app only gets round to it after every second tap.
            if i % 2 == 1 {
                for t in WaterTapLedger.waiting(queue, applied: applied) {
                    total += t.ml
                    applied = WaterTapLedger.remembering(t.id, in: applied)
                }
                XCTAssertEqual(shown(queue, ml: total, applied: applied).ml, (i + 1) * 250)
            }
        }
        XCTAssertEqual(total, 1000)
        XCTAssertTrue(WaterTapLedger.waiting(queue, applied: applied).isEmpty)
    }

    func testPruningKeepsWhatIsStillWaiting() {
        let queue = WaterTapLedger.enqueuing(tap("c"), onto: [tap("a"), tap("b")], applied: ["a"])
        XCTAssertEqual(queue.map(\.id), ["b", "c"])
    }

    func testAnIdIsRememberedOnceAndTheListStaysBounded() {
        XCTAssertEqual(WaterTapLedger.remembering("a", in: ["a"]), ["a"])
        let full = (0..<WaterTapLedger.rememberedCap).map(String.init)
        let next = WaterTapLedger.remembering("new", in: full)
        XCTAssertEqual(next.count, WaterTapLedger.rememberedCap)
        XCTAssertEqual(next.last, "new")
        XCTAssertFalse(next.contains("0"))
    }

    func testATapCountsInItsOwnWindowAndOnItsOwnDay() {
        let result = shown([tap("a", hour: 9), tap("b", hour: 13), tap("c", day: "2026-01-04")], ml: 500,
                           windows: [500, 0, 0, 0, 0, 0], applied: [])
        XCTAssertEqual(result.ml, 1000)
        XCTAssertEqual(result.windows, [500, 250, 250, 0, 0, 0])
        // Yesterday's figures are not today's.
        XCTAssertEqual(shown([tap("a")], ml: 3000, applied: [], publishedDay: "2026-01-04").ml, 250)
    }

    func testNothingFallsBelowZero() {
        let result = shown([tap("a", -250)], ml: 100, windows: [0, 100, 0, 0, 0, 0], applied: [])
        XCTAssertEqual(result.ml, 0)
        XCTAssertEqual(result.windows[1], 0)
    }

    func testAQueueFromAnOlderBuildStillReads() throws {
        let old = Data(#"[{"day":"2026-01-05","ml":250,"at":700000000.5}]"#.utf8)
        let first = try JSONDecoder().decode([WaterTap].self, from: old)
        let second = try JSONDecoder().decode([WaterTap].self, from: old)
        XCTAssertEqual(first.first?.ml, 250)
        XCTAssertEqual(first.first?.id, second.first?.id)
        // Rewritten by this build, the tap keeps the id it was given.
        let again = try JSONDecoder().decode([WaterTap].self, from: JSONEncoder().encode(first))
        XCTAssertEqual(again, first)
    }
}

import XCTest
import GRDB
import WhoopProtocol
@testable import WhoopStore

final class DisplayHistoryStoreTests: XCTestCase {

    private let t0 = 1_766_700_000

    private func room(_ ts: Int, co2: Int? = 800, temp: Int? = 215, humidity: Int? = 45, lux: Int? = 120) -> DisplayRoomSample {
        DisplayRoomSample(ts: ts, co2Ppm: co2, temperatureDeciC: temp, humidityPct: humidity, lux: lux)
    }

    private func phase(_ start: Int, _ end: Int, _ kind: DisplayPhase.Kind = .study) -> DisplayPhase {
        DisplayPhase(endTs: end, startTs: start, kind: kind, flags: 0, plannedMin: 50)
    }

    func testV47CreatesBothTables() async throws {
        let store = try await WhoopStore.inMemory()
        let tables = try await store.tableNames()
        XCTAssertTrue(tables.contains("displayRoom"))
        XCTAssertTrue(tables.contains("displayPhase"))
        let roomKey = try await store.primaryKeyColumns("displayRoom")
        let phaseKey = try await store.primaryKeyColumns("displayPhase")
        XCTAssertEqual(roomKey, ["ts"])
        XCTAssertEqual(phaseKey, ["endTs"])
    }

    func testTheSameEntryTwiceIsOneRowWithTheNewerValues() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDisplayHistory(room: [room(t0, co2: 800)], phases: [phase(t0 - 600, t0)])
        try await store.upsertDisplayHistory(room: [room(t0, co2: 910)], phases: [phase(t0 - 900, t0)])
        let rows = try await store.displayRoom(from: 0, to: t0)
        let phases = try await store.displayPhases(from: 0, to: t0)
        XCTAssertEqual(rows, [room(t0, co2: 910)])
        XCTAssertEqual(phases, [phase(t0 - 900, t0)])
    }

    func testMissingValuesAreStoredAsNull() async throws {
        let store = try await WhoopStore.inMemory()
        let empty = room(t0, co2: nil, temp: nil, humidity: nil, lux: nil)
        try await store.upsertDisplayHistory(room: [empty], phases: [])
        let rows = try await store.displayRoom(from: t0, to: t0)
        XCTAssertEqual(rows, [empty])
    }

    func testNewestIgnoresTimesInTheFuture() async throws {
        let store = try await WhoopStore.inMemory()
        let none = try await store.displayHistoryNewest(now: t0)
        XCTAssertEqual(none.room, 0)
        XCTAssertEqual(none.phase, 0)
        try await store.upsertDisplayHistory(room: [room(t0 - 300), room(t0 + 300)],
                                             phases: [phase(t0 - 900, t0 - 300), phase(t0, t0 + 120)])
        let newest = try await store.displayHistoryNewest(now: t0)
        XCTAssertEqual(newest.room, t0 - 300)
        XCTAssertEqual(newest.phase, t0 - 300)
    }

    func testReadsAreOldestFirstAndInclusive() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDisplayHistory(room: [room(t0), room(t0 - 600), room(t0 - 300)], phases: [])
        let rows = try await store.displayRoom(from: t0 - 600, to: t0 - 300)
        XCTAssertEqual(rows.map(\.ts), [t0 - 600, t0 - 300])
        let latest = try await store.latestDisplayRoom()
        XCTAssertEqual(latest?.ts, t0)
        let first = try await store.firstDisplayRoomTs()
        XCTAssertEqual(first, t0 - 600)
    }

    func testAPhaseOverTheEdgeOfTheRangeIsRead() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDisplayHistory(room: [], phases: [phase(t0 - 1_800, t0 + 1_800),
                                                                phase(t0 + 4_000, t0 + 5_000, .pause)])
        let before = try await store.displayPhases(from: t0 - 3_600, to: t0)
        let after = try await store.displayPhases(from: t0, to: t0 + 3_600)
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(after.count, 1)
    }
}

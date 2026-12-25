import Foundation
import GRDB
import WhoopProtocol

// MARK: - v47 store: the desk display's room readings and focus-timer phases
// Two tables without a deviceId: there is one display, and re-pairing it must not split its history. Both are
// upserts keyed by the entry's own time, because the display may send everything again. Kept for good: about
// 105,000 small rows a year, and the phone is where they live once the display has dropped them.

extension WhoopStore {

    /// Store what one packet run brought, in ONE transaction. An entry already there is replaced.
    public func upsertDisplayHistory(room: [DisplayRoomSample], phases: [DisplayPhase]) async throws {
        guard !room.isEmpty || !phases.isEmpty else { return }
        try syncWrite { db in
            if !room.isEmpty {
                let statement = try db.makeStatement(sql: """
                    INSERT INTO displayRoom (ts, co2Ppm, temperatureDeciC, humidityPct, lux)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(ts) DO UPDATE SET
                        co2Ppm = excluded.co2Ppm,
                        temperatureDeciC = excluded.temperatureDeciC,
                        humidityPct = excluded.humidityPct,
                        lux = excluded.lux
                    """)
                for r in room {
                    try statement.execute(arguments: [r.ts, r.co2Ppm, r.temperatureDeciC, r.humidityPct, r.lux])
                }
            }
            if !phases.isEmpty {
                let statement = try db.makeStatement(sql: """
                    INSERT INTO displayPhase (endTs, startTs, kind, flags, plannedMin)
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(endTs) DO UPDATE SET
                        startTs = excluded.startTs,
                        kind = excluded.kind,
                        flags = excluded.flags,
                        plannedMin = excluded.plannedMin
                    """)
                for p in phases {
                    try statement.execute(arguments: [p.endTs, p.startTs, p.kind.rawValue, p.flags, p.plannedMin])
                }
            }
        }
    }

    /// The newest stored times that are not in the future, 0 = none: what the next request asks "since". A
    /// time ahead of `now` would make the display think the phone is further along than it is.
    public func displayHistoryNewest(now: Int) async throws -> (room: Int, phase: Int) {
        try syncRead { db in
            let room = try Int.fetchOne(db, sql: "SELECT MAX(ts) FROM displayRoom WHERE ts <= ?", arguments: [now])
            let phase = try Int.fetchOne(db, sql: "SELECT MAX(endTs) FROM displayPhase WHERE endTs <= ?", arguments: [now])
            return (room ?? 0, phase ?? 0)
        }
    }

    /// Room readings over `[from, to]` inclusive, oldest first.
    public func displayRoom(from: Int, to: Int) async throws -> [DisplayRoomSample] {
        try syncRead { db in
            try Row.fetchAll(db, sql: "SELECT * FROM displayRoom WHERE ts >= ? AND ts <= ? ORDER BY ts ASC",
                             arguments: [from, to]).map(Self.roomSample)
        }
    }

    /// The newest room reading, or nil when there is none.
    public func latestDisplayRoom() async throws -> DisplayRoomSample? {
        try syncRead { db in
            try Row.fetchOne(db, sql: "SELECT * FROM displayRoom ORDER BY ts DESC LIMIT 1").map(Self.roomSample)
        }
    }

    /// The start of the stored history, or nil when there is none.
    public func firstDisplayRoomTs() async throws -> Int? {
        try syncRead { db in try Int.fetchOne(db, sql: "SELECT MIN(ts) FROM displayRoom") }
    }

    /// Phases that touch `[from, to]`, oldest first: one running over midnight belongs to both days.
    public func displayPhases(from: Int, to: Int) async throws -> [DisplayPhase] {
        try syncRead { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM displayPhase WHERE endTs >= ? AND startTs <= ? ORDER BY endTs ASC
                """, arguments: [from, to]).compactMap { row in
                let kind: Int = row["kind"]
                return DisplayPhase.Kind(rawValue: kind).map {
                    DisplayPhase(endTs: row["endTs"], startTs: row["startTs"], kind: $0,
                                 flags: row["flags"], plannedMin: row["plannedMin"])
                }
            }
        }
    }

    private static func roomSample(_ row: Row) -> DisplayRoomSample {
        DisplayRoomSample(ts: row["ts"], co2Ppm: row["co2Ppm"], temperatureDeciC: row["temperatureDeciC"],
                          humidityPct: row["humidityPct"], lux: row["lux"])
    }
}

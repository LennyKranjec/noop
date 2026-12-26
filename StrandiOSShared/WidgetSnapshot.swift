import Foundation

/// Small, Codable glance snapshot shared between the iOS app and its widget/Live-Activity extension
/// via an App Group. The app writes it; the widget reads it. Keeping it tiny avoids any cross-process
/// database access — the widget never opens SQLite.
public struct WidgetSnapshot: Codable, Equatable {
    public var recovery: Int?    // Charge (0–100)
    public var bpm: Int?
    public var batteryPct: Int?
    public var bonded: Bool
    public var updated: Date
    // Richer glance fields (#446). All OPTIONAL with nil defaults so a snapshot written by an OLDER app
    // build (which never encoded these keys) still decodes — Codable fills a missing optional with nil.
    public var effort: Int?      // Effort / strain on NOOP's 0–100 axis (ring fill is always this / 100)
    public var rest: Int?        // Rest (sleep_performance) score, 0–100
    public var hrv: Int?         // HRV (ms), whole-number for the glance
    public var restingHr: Int?   // Resting heart rate (bpm)
    // #313 Effort scale for the glance. Pre-formatted at publish time because the widget extension
    // cannot read the app's plain UserDefaults `effort.scale` key (it lives outside the App Group).
    // When nil (older snapshot), the widget falls back to whole-number `effort` on the 0–100 axis.
    public var effortDisplay: String?
    /// True when `effortDisplay` is on WHOOP's 0–21 axis; false/nil means 0–100. Accessibility only.
    public var effortWhoop: Bool?
    /// The last `HrTrace.windowSec` of heart rate, one point per minute, for the trace widget (#1957).
    ///
    /// Folded in by `save()` rather than by the callers that build a snapshot, which is the twin of the
    /// Android store owning it: nothing that publishes had to learn the retention rule. Optional so a
    /// snapshot written by an older build still decodes.
    public var hrSeries: [HrPoint]?
    /// Today's hourly stress curve for the stress widget (#2040), earliest to latest.
    ///
    /// Unlike `hrSeries` this is NOT folded by `save()`. It arrives complete from the publish that
    /// scored the day, so a publish either carries a whole day or says nothing about stress at all, and
    /// the live fast path simply carries the loaded value forward untouched. Optional so a snapshot
    /// written by an older build still decodes.
    public var stressSeries: [StressPoint]?
    /// Local day number `stressSeries` was scored for, or nil when no curve has been published.
    ///
    /// Read back as the staleness check: a curve from any day but today is dropped rather than drawn,
    /// so the widget cannot show yesterday's afternoon under today's date while waiting for the first
    /// scorable hour after midnight.
    public var stressDay: Int?

    // THE LOCK-SCREEN STRIP. All optional for the same reason as every field above: a snapshot written
    // by an older build must still decode.
    /// Today's steps so far — TODAY's, never the carried anchor day's.
    public var stepsToday: Int?
    /// Today's effort so far on the 0–100 axis, and its display string on the wearer's scale.
    public var effortToday: Int?
    public var effortTodayDisplay: String?
    /// The same effort unrounded, for the desk display, which shows a decimal. No widget draws it.
    public var effortTodayExact: Double?
    /// The top of today's recommended effort band, on the 0–100 axis.
    public var effortTarget: Int?
    /// Stress over the last ten minutes (0–3) and when it was read.
    public var stressNow: Double?
    public var stressNowAt: Date?
    /// The day (`yyyy-MM-dd`) `stepsToday` and the effort figures belong to. PER FIELD, because the
    /// strip used to judge "is this today's" by `updated`, which the live and water paths advance (or
    /// hold) without touching these figures — so a fresh stamp could vouch for a stale step count and a
    /// stale one could blank a fresh count. Each figure now carries the day it was read for.
    public var stepsDay: String?
    public var effortDay: String?
    /// When the Today screen last published the figures it was DISPLAYING (`publishTodayFigures`).
    /// While recent, the background publisher's own read yields to them rather than overwrite what the
    /// wearer just saw with a slightly different resolution of the same day.
    public var stripTodayAt: Date?

    // THE WATER WIDGET.
    /// Whether hydration tracking is on in the app.
    public var waterEnabled: Bool?
    /// The day the water figures belong to (`yyyy-MM-dd`), the total logged, and the day's goal, in ml.
    public var waterDay: String?
    public var waterMl: Int?
    public var waterGoalMl: Int?
    /// What was drunk in each window of the drinking plan, in ml, in the plan's order (`waterDay`'s day).
    public var waterWindowMl: [Int]?
    /// The widget's own taps these figures already contain (`WaterTapLedger`).
    public var waterAppliedTaps: [String]?

    // THE LEVEL WIDGET. Optional for the same reason as every field above.
    /// The level of the day the app is SHOWING, rounded exactly as the radar rounds it, and the day that
    /// level is FOR.
    ///
    /// PER-FIELD DAY STAMPS, like the strip's steps and effort and for the same reason: `updated` is
    /// advanced by the live and water publishes, which know nothing about the level, so it can neither
    /// vouch for a stale level nor blank a fresh one. `levelDay` — not `updated` — is what decides
    /// whether the tile may say "today".
    public var levelValue: Int?
    public var levelDay: String?
    /// How much of the formula the level actually rested on, 0–1 (`LevelBreakdown.coverage`), and whether
    /// the day was written at its deadline with its night only partly in (`FrozenLevel.partial`). Either
    /// one makes the tile mark the figure as partial rather than present it as a whole measurement.
    public var levelCoverage: Double?
    public var levelPartial: Bool?
    /// The written level of the day BEFORE `levelDay`, and that day's own key. The delta is DERIVED from
    /// the two on read rather than stored, so the arrow, the signed figure and the number can never
    /// disagree — and the key is what proves the two days are adjacent before any delta is shown.
    public var levelPrevValue: Int?
    public var levelPrevDay: String?
    /// When the app last published a level state — INCLUDING the honest "there is no level yet" one.
    ///
    /// nil therefore means "the app has never told us", which is a different thing from "there is none".
    /// That is exactly the distinction the water tile got wrong: a fresh install where nothing had been
    /// published read as the wearer having turned the setting off. A tile that has never been told asks
    /// for the app to be opened; one that has been told says the day is not scored yet.
    public var levelPublishedAt: Date?

    public init(recovery: Int?, bpm: Int?, batteryPct: Int?, bonded: Bool, updated: Date,
                effort: Int? = nil, rest: Int? = nil, hrv: Int? = nil, restingHr: Int? = nil,
                effortDisplay: String? = nil, effortWhoop: Bool? = nil,
                hrSeries: [HrPoint]? = nil, stressSeries: [StressPoint]? = nil,
                stressDay: Int? = nil) {
        self.recovery = recovery
        self.bpm = bpm
        self.batteryPct = batteryPct
        self.bonded = bonded
        self.updated = updated
        self.effort = effort
        self.rest = rest
        self.hrv = hrv
        self.restingHr = restingHr
        self.effortDisplay = effortDisplay
        self.effortWhoop = effortWhoop
        self.hrSeries = hrSeries
        self.stressSeries = stressSeries
        self.stressDay = stressDay
    }

    /// The curve to DRAW: what was published, unless it belongs to a day that is over.
    ///
    /// Resolved on read rather than cleared on write, the same discipline `HrTrace.prune` applies to
    /// age: nothing runs at midnight to tidy the App Group, so the check has to happen where the value
    /// is used. Calendar is injectable so a test can cross a rollover without waiting for one.
    public func stressCurve(now: Date = Date(), calendar: Calendar = .current) -> [StressPoint] {
        guard let stressDay, let stressSeries,
              stressDay == WidgetSnapshot.localDayNumber(now, calendar: calendar) else { return [] }
        return stressSeries
    }

    /// Days since the epoch on the LOCAL calendar, corresponding to Kotlin's
    /// `LocalDate.toEpochDay()` built-in.
    ///
    /// Counted by the calendar rather than by dividing the day's start by 86 400. That arithmetic is
    /// wrong on a DST day and measurably so: walking a year of local noons, `Europe/London` produces
    /// ONE day whose number equals the previous day's, because its winter offset is UTC and a
    /// 23-hour day then lands inside the same 86 400-second bucket. On that day the widget would have
    /// read yesterday's curve as today's and drawn it, which is the one thing this number exists to
    /// prevent. The calendar knows how long each local day actually was.
    public static func localDayNumber(_ date: Date, calendar: Calendar = .current) -> Int {
        let epoch = calendar.startOfDay(for: Date(timeIntervalSince1970: 0))
        return calendar.dateComponents([.day], from: epoch,
                                       to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// App Group suite the app and widget both use. Injected from the `APP_GROUP_ID` build setting
    /// (see project.yml) via the `AppGroupIdentifier` Info.plist key, so the value lives in exactly
    /// one place rather than being duplicated here. Must match the `com.apple.security.application-groups`
    /// entitlement on both targets (which also reads `$(APP_GROUP_ID)`). If the entitlement is missing on
    /// either side, `UserDefaults(suiteName:)` returns nil and every consumer (PendingIntents,
    /// WidgetSnapshot.publish, Live Activity) silently no-ops — see `assertGroupProvisioned` for the
    /// debug-time canary. The fallback is the canonical upstream group and only applies if the Info.plist
    /// key is somehow absent (each process reads its OWN bundle, so the app and the widget extension
    /// each carry the key in their generated Info.plist).
    public static let suiteName: String = {
        resolveSuiteName(infoDictionary: Bundle.main.infoDictionary ?? [:],
                         provisionedGroups: provisionedGroups(profile: embeddedProfile()))
    }()
    public static let storageKey = "noop.widget.snapshot"

    /// Resolve the App Group the current signature actually grants.
    ///
    /// AltStore / SideStore must make every App Group unique to the user's signing team. During
    /// re-signing they append the team identifier to the group requested by the downloaded app and
    /// publish the resulting, provisioned identifiers in `ALTAppGroups` in each bundle's Info.plist.
    /// Reading only the build-time `AppGroupIdentifier` therefore points at an unprovisioned container
    /// in a sideloaded build, even though the host app and widget extension were both signed correctly.
    ///
    /// NEWER SIDESTORE BUILDS NO LONGER WRITE `ALTAppGroups` (they read their own groups from the signature).
    /// So the groups in the bundle's own provisioning profile are read too: that file is what the signature
    /// grants, whichever sideloader wrote it. Bundles without either keep using `AppGroupIdentifier`.
    static func resolveSuiteName(infoDictionary: [String: Any], provisionedGroups: [String] = []) -> String {
        let configured = (infoDictionary["AppGroupIdentifier"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The profile first: it is what the signature grants. `ALTAppGroups` is a note about it.
        let listed = infoDictionary["ALTAppGroups"] as? [String] ?? []
        for source in [provisionedGroups, listed] {
            let groups = source
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.hasPrefix("group.") }
            if let configured, !configured.isEmpty,
               let provisioned = groups.first(where: {
                   $0 == configured || $0.hasPrefix(configured + ".")
               }) {
                return provisioned
            }
            if groups.count == 1, let provisioned = groups.first {
                return provisioned
            }
        }
        if let configured, !configured.isEmpty {
            return configured
        }
        return "group.com.noopapp.noop"
    }

    /// The provisioning profile inside this process's own bundle (the app and the widget each carry one), or
    /// nil when there is none — the simulator, the Mac app.
    private static func embeddedProfile() -> Data? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else { return nil }
        return try? Data(contentsOf: url)
    }

    /// The App Groups a provisioning profile grants. The profile is a signed envelope around a plain XML
    /// property list, so the list is cut out by its own start and end marks. Empty when it cannot be read.
    static func provisionedGroups(profile: Data?) -> [String] {
        guard let profile,
              let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                from: profile.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    /// Debug-only canary: trips on the first run after a misprovisioning so the silent no-op gets
    /// caught immediately rather than masquerading as "widget shows nothing yet." Release builds do
    /// nothing — App Store apps can't crash on a missing entitlement.
    public static func assertGroupProvisioned() {
        assert(UserDefaults(suiteName: suiteName) != nil,
               "App Group '\(suiteName)' not provisioned on this target — check the entitlement.")
    }

    public static var placeholder: WidgetSnapshot {
        // Gallery / pre-publish stand-in: realistic Charge · Effort · Rest on the 0–100 axis so the
        // three-ring Home Screen layouts (and the large grid) preview with filled arcs, not dashes.
        WidgetSnapshot(recovery: 72, bpm: 58, batteryPct: 84, bonded: true, updated: Date(),
                       effort: 38, rest: 81, hrv: 64, restingHr: 52,
                       effortDisplay: "38", effortWhoop: false)
    }

    /// Honest runtime state when the app has not published a readable snapshot yet. Unlike
    /// `placeholder`, this is user-visible and must never imply that sample data is real.
    static var unavailable: WidgetSnapshot {
        WidgetSnapshot(recovery: nil, bpm: nil, batteryPct: nil, bonded: false, updated: .distantPast)
    }

    /// Read the last-published snapshot from the shared suite, if any.
    ///
    /// A blob that will not decode STRICTLY is retried without the two nested series rather than
    /// discarded. Every scalar here is optional so an older build's snapshot decodes, but the series
    /// carry their OWN point types (`HrPoint`, `StressPoint`), and a non-optional field added to one of
    /// those would make the whole snapshot undecodable — the widget would then read a full, current
    /// snapshot as "nothing has ever been published", which is how the water tile came to claim the
    /// setting was off. Dropping a trace the widget can redraw is a far smaller loss than dropping the
    /// day's figures with it.
    public static func load() -> WidgetSnapshot? {
        guard let defaults = UserDefaults(suiteName: suiteName),
              let data = defaults.data(forKey: storageKey) else { return nil }
        if let snap = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) { return snap }
        return decodeWithoutSeries(data)
    }

    /// Decode a snapshot whose nested series are unreadable, keeping everything else.
    ///
    /// `internal` rather than private so the test bundle can put a deliberately-broken blob through it
    /// without an App Group.
    static func decodeWithoutSeries(_ data: Data) -> WidgetSnapshot? {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        object.removeValue(forKey: "hrSeries")
        object.removeValue(forKey: "stressSeries")
        guard let trimmed = try? JSONSerialization.data(withJSONObject: object),
              let snap = try? JSONDecoder().decode(WidgetSnapshot.self, from: trimmed) else { return nil }
        return snap
    }

    // MARK: - Is water tracking on? (the App Group mirror)

    /// The App Group mirror of the app's hydration opt-in.
    ///
    /// The setting itself lives in the APP's own `UserDefaults.standard` under
    /// `HydrationStore.enabledKey`, which every in-app view binds with `@AppStorage` and which the
    /// widget extension — a different process with a different container — cannot read. Until now the
    /// widget's only view of it was `WidgetSnapshot.waterEnabled`, written by a FULL publish; on a fresh
    /// install nothing had published yet, so `waterEnabled ?? false` presented "we have never been told"
    /// as "the wearer turned it off" and the tile told them to go and enable a setting that was already
    /// on. This key is that one fact, mirrored into the shared suite by the single owner
    /// (`WidgetSnapshot.publishWaterEnabled`) whenever it is read or changed — so the widget has an
    /// answer before any snapshot exists, and `nil` here means genuinely "not known yet".
    public static let waterEnabledKey = "noop.widget.waterEnabled"

    /// What the widget knows about hydration tracking. `unknown` is NOT `off`.
    public enum WaterTracking: Equatable {
        case on
        case off
        /// Nothing has been published into the App Group yet (fresh install, or the suite is
        /// unreachable). The tile must ask the wearer to open the app, never claim the setting is off.
        case unknown
    }

    /// The mirrored opt-in, or nil when it has never been written.
    ///
    /// `object(forKey:)` rather than `bool(forKey:)`: the whole point is to tell an absent value from a
    /// stored `false`, and `bool` collapses the two.
    public static func waterEnabledMirror(defaults: UserDefaults?) -> Bool? {
        defaults?.object(forKey: waterEnabledKey) as? Bool
    }

    /// Write the mirror. Returns true only when the stored value actually MOVED, so a caller can spend a
    /// widget reload on a real change and nothing on a re-confirmation.
    @discardableResult
    public static func setWaterEnabledMirror(_ on: Bool) -> Bool {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return false }
        guard waterEnabledMirror(defaults: defaults) != on else { return false }
        defaults.set(on, forKey: waterEnabledKey)
        return true
    }

    /// Resolve the three states. Pure, so the rendering decision is testable without an App Group.
    ///
    /// The mirror wins where it exists: it is written by the single owner on every launch and on every
    /// change of the setting, so it is never staler than the snapshot's copy. The snapshot's
    /// `waterEnabled` is the fallback for a snapshot written by a build older than the mirror. Only when
    /// NEITHER has anything to say is the answer unknown.
    public static func waterTracking(snapshot: WidgetSnapshot?, mirror: Bool?) -> WaterTracking {
        if let mirror { return mirror ? .on : .off }
        if let enabled = snapshot?.waterEnabled { return enabled ? .on : .off }
        return .unknown
    }

    /// As above, reading the mirror out of the shared suite.
    public static func waterTracking(snapshot: WidgetSnapshot?) -> WaterTracking {
        waterTracking(snapshot: snapshot,
                      mirror: waterEnabledMirror(defaults: UserDefaults(suiteName: suiteName)))
    }

    /// Persist this snapshot into the shared suite, folding the live bpm into the trace on the way.
    ///
    /// The fold happens HERE, not in the callers that build a snapshot, so nothing that publishes has to
    /// know the retention rule — the twin of the Android store owning it. A snapshot with no bpm leaves
    /// the stored trace alone rather than truncating it, so a quiet strap does not erase the history the
    /// widget is drawing.
    public func save() {
        save(previousSeries: WidgetSnapshot.load()?.hrSeries ?? [])
    }

    /// As `save()`, for a caller that already holds the stored snapshot.
    ///
    /// The publish path loads `previous` to decide whether anything changed, and `save()` was then
    /// decoding the same App Group blob a second time just to reach the trace. Handing the series in
    /// costs the caller nothing and removes a full JSON decode from every publish.
    public func save(previousSeries: [HrPoint]) {
        guard let defaults = UserDefaults(suiteName: WidgetSnapshot.suiteName) else { return }
        var toStore = self
        let previous = previousSeries
        let nowSec = Int64(updated.timeIntervalSince1970)
        toStore.hrSeries = bpm.map { HrTrace.append(previous, ts: nowSec, bpm: $0, nowSec: nowSec) }
            ?? HrTrace.prune(previous, nowSec: nowSec)
        guard let data = try? JSONEncoder().encode(toStore) else { return }
        defaults.set(data, forKey: WidgetSnapshot.storageKey)
    }

    /// Does the TRACE need a point, even though nothing the header renders has changed?
    ///
    /// `renderedContentChanged` compares bpm, not history, so a steady heart — the ordinary case at rest
    /// — produced no publish and therefore no new trace point. The trace would stop advancing while the
    /// strap streamed happily, and pruning would eventually empty it. Android does not have this problem
    /// because its PushGate re-admits an unchanged key once a minute; this is that rule.
    ///
    /// Keyed on the BUCKET rather than elapsed seconds, so it asks for a write exactly when
    /// `HrTrace.append` would actually record one, and never more often.
    static func traceNeedsPoint(previous: WidgetSnapshot?, bpm: Int?, now: Date) -> Bool {
        guard let bpm, bpm > 0 else { return false }
        guard let last = previous?.hrSeries?.last else { return true }
        return Int64(now.timeIntervalSince1970) / HrTrace.bucketSec > last.ts / HrTrace.bucketSec
    }

    /// Whether publishing `next` would change anything the widget actually renders. `updated` is
    /// deliberately excluded: no widget family displays it, and treating a fresh timestamp as content
    /// would defeat deduplication because every otherwise-identical build creates a new date.
    ///
    /// Shared by the full score publish and the live-only fast path so a redundant foreground, repository,
    /// battery, or connection signal does not rewrite App-Group defaults and ask WidgetKit to rebuild an
    /// identical timeline. nil means the app has never published, so the first snapshot always writes.
    static func renderedContentChanged(from previous: WidgetSnapshot?, to next: WidgetSnapshot) -> Bool {
        guard let previous else { return true }
        return previous.recovery != next.recovery
            || previous.bpm != next.bpm
            || previous.batteryPct != next.batteryPct
            || previous.bonded != next.bonded
            || previous.effort != next.effort
            || previous.rest != next.rest
            || previous.hrv != next.hrv
            || previous.restingHr != next.restingHr
            || previous.effortDisplay != next.effortDisplay
            || previous.effortWhoop != next.effortWhoop
            // The curve joins the comparison (#2040): a publish that scored a fresh hour and changed
            // nothing else would otherwise be deduped away, and the widget would sit an hour behind
            // until some unrelated field moved. The DAY joins it too, so the first publish after
            // midnight still reaches WidgetKit even when the new day has no scored hour yet.
            || previous.stressSeries != next.stressSeries
            || previous.stressDay != next.stressDay
            || previous.stepsToday != next.stepsToday
            || previous.effortToday != next.effortToday
            || previous.effortTodayDisplay != next.effortTodayDisplay
            || previous.effortTarget != next.effortTarget
            || previous.stressNow != next.stressNow
            // A re-read that found the SAME stress still has to land, or the stored reading ages out of
            // `stressForStrip`'s window while being confirmed every few minutes. Admitted once it has
            // moved a quarter of an hour, not on every read.
            || stampMoved(previous.stressNowAt, next.stressNowAt, by: 15 * 60)
            || previous.stepsDay != next.stepsDay
            || previous.effortDay != next.effortDay
            || previous.waterEnabled != next.waterEnabled
            || previous.waterDay != next.waterDay
            || previous.waterMl != next.waterMl
            || previous.waterGoalMl != next.waterGoalMl
            || previous.waterWindowMl != next.waterWindowMl
            || previous.waterAppliedTaps != next.waterAppliedTaps
            || previous.levelValue != next.levelValue
            || previous.levelDay != next.levelDay
            || previous.levelCoverage != next.levelCoverage
            || previous.levelPartial != next.levelPartial
            || previous.levelPrevValue != next.levelPrevValue
            || previous.levelPrevDay != next.levelPrevDay
            // The stamp joins the comparison as a PRESENCE check only. The first publish that says "there
            // is no level yet" changes nothing else at all, and it still has to reach WidgetKit so the
            // tile stops asking for the app to be opened; later re-confirmations of the same state must
            // not spend a reload, which is why the DATE itself is not compared (and why `publishLevel`
            // writes it once and then leaves it alone).
            || (previous.levelPublishedAt == nil) != (next.levelPublishedAt == nil)
    }

    private static func stampMoved(_ a: Date?, _ b: Date?, by seconds: TimeInterval) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case let (a?, b?): return abs(b.timeIntervalSince(a)) >= seconds
        default: return true
        }
    }

    /// How long a live stress read stands for "now" on the strip.
    public static let stressNowMaxAge: TimeInterval = 45 * 60

    /// The stress the strip shows: the live ten-minute read while it is recent, else the latest scored
    /// half-hour of today's curve, else nothing.
    public func stressForStrip(now: Date = Date(), calendar: Calendar = .current) -> Double? {
        if let stressNow, let at = stressNowAt, now.timeIntervalSince(at) < Self.stressNowMaxAge { return stressNow }
        return stressCurve(now: now, calendar: calendar).last(where: { $0.level != nil })?.level
    }

    // MARK: - The lock-screen strip

    /// The strip widget's kind, so the app can reload it alone.
    public static let stripWidgetKind = "TelosStripWidget"
    /// The step goal the strip's bar fills toward — the same 10 000 Today's steps tile measures against.
    public static let stepsGoal = 10_000
    /// The hour Today's LOGICAL day rolls (`Repository.logicalDayRolloverHour`, restated because the widget
    /// extension cannot see the app module). Between midnight and this hour Today still shows the day
    /// before, and so does the strip.
    static let stripRolloverHour = 4
    /// How long figures the Today screen published stay authoritative over the background publisher's.
    static let todayFiguresAuthority: TimeInterval = 20 * 60

    /// Is `day` the day the strip should be showing at `now`: the calendar day, or — before the 04:00
    /// rollover — the logical day Today is still on.
    public static func isStripDayCurrent(_ day: String?, now: Date = Date(),
                                         calendar: Calendar = .current) -> Bool {
        guard let day else { return false }
        return day == dayKey(now, calendar: calendar)
            || day == dayKey(now.addingTimeInterval(-Double(stripRolloverHour) * 3_600), calendar: calendar)
    }

    /// Today's steps for the strip, or nil when the stored count belongs to another day.
    public func stripSteps(now: Date = Date(), calendar: Calendar = .current) -> Int? {
        Self.isStripDayCurrent(stepsDay, now: now, calendar: calendar) ? stepsToday : nil
    }

    /// Whether the stored effort figures (value, display, target) belong to the day being shown.
    public func stripEffortIsCurrent(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        Self.isStripDayCurrent(effortDay, now: now, calendar: calendar)
    }

    /// Fold the BACKGROUND publisher's strip figures over what is already stored.
    ///
    /// The Today screen publishes exactly what it displays; the full publish is the fallback for when it
    /// is not running. So the stored figures win while Today published them recently (and they are still
    /// for the current day), and a fallback that could not resolve a figure keeps the stored one for the
    /// same day rather than blank it. The live stress read keeps whichever is newer, while it is fresh.
    static func mergeStripFallback(stored: WidgetSnapshot?, into next: inout WidgetSnapshot,
                                   now: Date, calendar: Calendar = .current) {
        guard let stored else { return }
        next.stripTodayAt = stored.stripTodayAt
        let todayOwns = stored.stripTodayAt.map { now.timeIntervalSince($0) < todayFiguresAuthority } ?? false
        if isStripDayCurrent(stored.stepsDay, now: now, calendar: calendar),
           stored.stepsToday != nil, todayOwns || next.stepsToday == nil {
            next.stepsToday = stored.stepsToday
            next.stepsDay = stored.stepsDay
        }
        if isStripDayCurrent(stored.effortDay, now: now, calendar: calendar),
           stored.effortToday != nil, todayOwns || next.effortToday == nil {
            next.effortToday = stored.effortToday
            next.effortTodayDisplay = stored.effortTodayDisplay
            next.effortTodayExact = stored.effortTodayExact
            next.effortTarget = stored.effortTarget ?? next.effortTarget
            next.effortDay = stored.effortDay
        }
        if let at = stored.stressNowAt, now.timeIntervalSince(at) < stressNowMaxAge,
           at > (next.stressNowAt ?? .distantPast) {
            next.stressNow = stored.stressNow
            next.stressNowAt = at
        }
    }

    /// Today's key, `yyyy-MM-dd`, built without a formatter so the widget can call it every render.
    public static func dayKey(_ date: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        func pad(_ v: Int, _ w: Int) -> String {
            let s = String(v)
            return s.count >= w ? s : String(repeating: "0", count: w - s.count) + s
        }
        return pad(c.year ?? 0, 4) + "-" + pad(c.month ?? 0, 2) + "-" + pad(c.day ?? 0, 2)
    }

    // MARK: - The level widget

    /// The level widget's kind, so the app can reload it alone.
    public static let levelWidgetKind = "TelosLevelWidget"

    /// A level is PARTIAL below this much coverage — `LevelBreakdown.isPartialCoverage`'s own threshold,
    /// restated because the widget extension links no analytics package. `StrandTests` compiles both and
    /// pins the two together, the same arrangement `StressTrace.highBandFloor` has.
    public static let levelFullCoverage: Double = 0.999

    /// What the level tile should draw. Pure, so the ENTIRE decision — which of the states, whether there
    /// is a delta at all, whether the day may be called today — is testable without an App Group.
    ///
    /// NOTHING IS COMPUTED HERE OR IN THE WIDGET. Every figure is a ledger value the app published; a day
    /// missing from the ledger is a gap, and a gap draws as a gap.
    public enum LevelRender: Equatable {
        /// The app has never published a level state: a fresh install, or a build older than these
        /// fields. NOT the same as having no level — the tile asks for the app to be opened once.
        case unknown
        /// The app published, and there is no level to show: nothing scorable yet, or the day settled as
        /// a gap because too little of the formula had data behind it. The app shows "–" here, so does this.
        ///
        /// NOT named `none`: an enum case called that collides with `Optional.none` at every use site,
        /// which is exactly the sort of ambiguity a rendering decision should not be resting on.
        case notScored
        case level(Level)

        public struct Level: Equatable {
            /// The level, rounded as the app rounds it.
            public let value: Int
            /// The day this level is FOR.
            public let day: String
            /// Points against the day before `day`, or nil when that day has no written level. Then there
            /// is NO delta — nothing draws a "+0", which would claim a comparison that was never made.
            public let delta: Int?
            /// Part of the formula had no data behind it, or the day was written at its deadline with its
            /// night only partly in.
            public let partial: Bool
            /// How many days behind the render date `day` is: 0 is today, 1 is yesterday. nil when the two
            /// cannot be compared (a malformed key, or a day AHEAD of the render date after a clock
            /// change) — and nil counts as not-today, so nothing can present a stale day as today's.
            public let daysBehind: Int?

            public init(value: Int, day: String, delta: Int?, partial: Bool, daysBehind: Int?) {
                self.value = value
                self.day = day
                self.delta = delta
                self.partial = partial
                self.daysBehind = daysBehind
            }

            /// Whether the figure IS the render day's own level. Everything else is a written past day.
            public var isToday: Bool { daysBehind == 0 }
        }
    }

    /// Resolve the level tile's state from the stored snapshot. `nil` snapshot is `.unknown`.
    public static func levelRender(snapshot: WidgetSnapshot?, now: Date = Date(),
                                   calendar: Calendar = .current) -> LevelRender {
        guard let snapshot, snapshot.levelPublishedAt != nil else { return .unknown }
        guard let value = snapshot.levelValue, let day = snapshot.levelDay else { return .notScored }
        // THE DELTA NEEDS THE DAY BEFORE, PROVEN. A stored previous day that is not adjacent — a gap in
        // the ledger, a snapshot half-updated across a rollover — is not "yesterday", so it yields no
        // delta at all rather than a difference across an unknown span.
        var delta: Int?
        if let prev = snapshot.levelPrevValue, let prevDay = snapshot.levelPrevDay,
           prevDay == dayBefore(day, calendar: calendar) {
            delta = value - prev
        }
        let partial = snapshot.levelPartial == true
            || (snapshot.levelCoverage.map { $0 < levelFullCoverage } ?? false)
        return .level(LevelRender.Level(value: value, day: day, delta: delta, partial: partial,
                                       daysBehind: daysBehind(day, now: now, calendar: calendar)))
    }

    /// `yyyy-MM-dd` back to the start of that local day. The widget extension cannot see the app's
    /// `LevelWiring.date(from:)`, so the parse is restated — the same reason `dayKey` builds the string
    /// without a formatter.
    public static func day(from key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
        else { return nil }
        var c = DateComponents()
        c.year = year; c.month = month; c.day = day
        return calendar.date(from: c)
    }

    /// The key of the day before `key`, or nil when `key` will not parse.
    ///
    /// Through the CALENDAR, never by subtracting 86 400: a DST day is 23 or 25 hours long, and the one
    /// thing this is used for is proving two ledger days are adjacent.
    public static func dayBefore(_ key: String, calendar: Calendar = .current) -> String? {
        guard let date = day(from: key, calendar: calendar),
              let before = calendar.date(byAdding: .day, value: -1, to: date) else { return nil }
        return dayKey(before, calendar: calendar)
    }

    /// How many local days `key` is behind `now`: 0 for today, 1 for yesterday. nil when `key` will not
    /// parse or is AHEAD of `now` — a day the render date has not reached cannot be described at all, and
    /// guessing would be the one mistake this exists to prevent.
    public static func daysBehind(_ key: String, now: Date, calendar: Calendar = .current) -> Int? {
        guard let date = day(from: key, calendar: calendar) else { return nil }
        guard let diff = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                                 to: calendar.startOfDay(for: now)).day,
              diff >= 0 else { return nil }
        return diff
    }

    /// The signed delta as the tile prints it, or nil when there is none.
    ///
    /// A GENUINE NO-CHANGE IS "±0", not "+0": "+0" reads as a rise that rounded away, and the absence of
    /// a delta must look like nothing at all rather than like a zero.
    public static func levelDeltaText(_ delta: Int?) -> String? {
        guard let delta else { return nil }
        if delta == 0 { return "±0" }
        return (delta > 0 ? "+" : "\u{2212}") + "\(abs(delta))"
    }

    /// The one line under the figure. Pure, so "a stale day never reads as today" is a test rather than a
    /// code-reading exercise.
    public static func levelCaption(_ render: LevelRender) -> String {
        switch render {
        case .unknown: return "open Telos to score"
        case .notScored: return "not scored yet"
        case .level(let level):
            switch level.daysBehind {
            case 0: return level.delta == nil ? "no day before" : "vs yesterday"
            case 1: return "yesterday's level"
            case .some(let n): return "\(n) days ago"
            case .none: return "last scored level"
            }
        }
    }

    /// Carry the LEVEL fields over a full publish.
    ///
    /// `publish` builds its snapshot from scratch, and the level does not come from the repository at
    /// all — it comes from the ledger, through `LevelBarModel`. A full publish therefore knows nothing
    /// about it and must not blank it, exactly like the stress curve it carries forward.
    static func carryLevel(stored: WidgetSnapshot?, into next: inout WidgetSnapshot) {
        guard let stored else { return }
        next.levelValue = stored.levelValue
        next.levelDay = stored.levelDay
        next.levelCoverage = stored.levelCoverage
        next.levelPartial = stored.levelPartial
        next.levelPrevValue = stored.levelPrevValue
        next.levelPrevDay = stored.levelPrevDay
        next.levelPublishedAt = stored.levelPublishedAt
    }

    /// A live-only update may reuse score fields only within the same local calendar day. At rollover,
    /// the full publisher must resolve `Repository.widgetAnchor` again so yesterday's Charge/Rest cannot
    /// be carried forward indefinitely by a stream of HR updates. Calendar is injectable for deterministic
    /// tests; production uses the user's current calendar and time zone.
    static func liveUpdateRequiresFullBuild(previous: WidgetSnapshot?, now: Date,
                                            calendar: Calendar = .current) -> Bool {
        guard let previous else { return true }
        return !calendar.isDate(previous.updated, inSameDayAs: now)
    }
}

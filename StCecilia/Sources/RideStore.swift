import Foundation

/// One bus stop on the route.
final class RideStop {
    var number: Int
    var label: String
    var name: String
    var lat: Double
    var lng: Double
    var radius: Double
    var acc: Double?          // per-stop accuracy limit; nil -> 50 m default
    // v88 (P6): scheduled time from the ride config (Toronto minutes
    // since midnight, carried as `timeMin`); nil/absent -> no time,
    // so delaySec stays null. St Cecilia configs normally carry null.
    var timeMin: Int?
    var reached = false
    var skipped = false

    init(json: [String: Any], index: Int) {
        number = json["number"] as? Int ?? (index + 1)
        label = json["label"] as? String ?? "Stop \(index + 1)"
        name = json["name"] as? String ?? ""
        lat = json["lat"] as? Double ?? 0
        lng = json["lng"] as? Double ?? 0
        radius = json["radius"] as? Double ?? 30
        if let a = json["acc"] as? Double {
            acc = a
        } else if let a = json["acc"] as? Int {
            acc = Double(a)
        }
        if let t = json["timeMin"] as? Int {
            timeMin = t
        } else if let t = json["timeMin"] as? Double {
            timeMin = Int(t)
        }
        reached = json["reached"] as? Bool ?? false
        skipped = json["skipped"] as? Bool ?? false
    }

    func toJSON() -> [String: Any] {
        var d: [String: Any] = [
            "number": number,
            "label": label,
            "name": name,
            "lat": lat,
            "lng": lng,
            "radius": radius,
            "reached": reached,
            "skipped": skipped
        ]
        d["acc"] = acc ?? NSNull()
        if let tm = timeMin {
            d["timeMin"] = tm
        } else {
            d["timeMin"] = NSNull()
        }
        return d
    }
}

/// Full ride config, mirroring the JSON the web page sends via
/// NativeBridge.startRide() (same shape as the Android app).
final class RideState {
    var page = "am"
    var tab = "am"
    var topic = ""
    // Live Tracker (v50): Firebase position-writer config, riding the
    // page config alongside the topic. Values live in the driver
    // page's config only; never logged (the path is a secret).
    var fbBase = ""
    var fbPath = ""
    var deviceId = ""
    var deviceLabel = ""
    var myStopAm = ""
    var myStopPm = ""
    // v61: My Home Stop (PM walk-home phase). Flat config fields
    // (0 = unset); walkPhase persists with the ride.
    var homeLat = 0.0
    var homeLng = 0.0
    var walkPhase = false
    var followerOn = true
    var sound = false
    var snapDistance = 100.0
    var schedEnabled = false
    // v64: the page's SLC switch. Default ON — a config without
    // the key (older page, a persisted ride) keeps SLC available.
    var slcEnabled = true
    // v87: the page's Refresh start switch. Default ON, same
    // reasoning as slcEnabled.
    var refreshEnabled = true
    var schedOn1 = 480
    var schedOff1 = 600
    var schedOn2 = 930
    var schedOff2 = 1110
    var schedWeekdaysOnly = true
    var scheduledRide = false
    // v55: this ride was started by the SLC auto-start evaluator —
    // subject to the 15-minute no-progress abandon. Stamped ONLY via
    // the one-shot flag consumed in createFreshRide.
    var slcStarted = false
    // v87: which trigger started this ride (the A2 vocabulary):
    // manual / alarm / open / slc / geofence-exit / geofence-enter /
    // refresh / remote. Stamped in createFreshRide from the one-shot
    // pendingStartTrigger; persisted with the ride.
    var startTrigger = ""
    var stops: [RideStop] = []
    // Unified ride-state identity (Phase 1, shadow mode): stamped fresh at
    // ride start, carried across applyConfig progress merges, persisted
    // with the ride. Legacy states have none and keep none.
    var rideId = ""
    var startedAt: Int = 0          // epoch milliseconds
    var startSource = ""            // "manual" / "schedule"
    var routeFingerprint = ""
    var revision = 0
    var lastFixTime: Date?
    var lastFixAccuracy: Double = -1
    // Unified ride-state Phase 2: terminal "ended" marker (distinct from
    // completed) and the async-ending flag set while a multi-step ending
    // (got-off chain) is in flight. Round-tripped like the identity fields.
    var ended = false
    var endedAt: Int = 0            // epoch milliseconds
    var endReason = ""
    var ending = false
    // Phase 4 ENABLE: one recovery credit per ride, persisted with the
    // ride state so it survives process death. Fresh rides start with
    // credit available; a persisted v41 ride has no such field in its
    // JSON and decodes (below) to available.
    var recoveryCreditAvailable = true
    /// Set when finishRide() completes the route. The persisted state is
    /// kept (not deleted) so the WebView can show the arrived UI on resume.
    var completed = false
    var completedAt: Date?
    // v88 Trip Summary: distance accumulation + frozen-record state.
    // One phone-side computation, one record: at the ending the tracker
    // writes trips/<deviceId>/<yyyy-MM-dd>/<rideId> and freezes the same
    // payload into TripSummaryStore for the phone card, so the followers
    // and the phone render identical numbers (spec D3/D7). St Cecilia
    // has no timetable, so tripHasDelay stays false and delaySec writes
    // null (dash) by design (D5).
    var tripTotalM = 0.0            // accumulated metres (all ride fixes)
    var tripAnchorLat = 0.0         // last gate-passing fix (the anchor)
    var tripAnchorLng = 0.0
    var tripHasAnchor = false
    var tripHasFix = false          // any gate-passing fix seen (D11)
    var tripOnBusTaken = false      // D13 first-on-bus snapshot taken
    var tripOffsetM = 0.0           // total at the first on-bus fire
    var tripSumStartTs: Int = 0     // epoch ms of the first on-bus fire
    var tripDelaySec: Int = 0
    var tripHasDelay = false
    var tripWritten = false         // the record write fires exactly once
    var tripPersistMarkM = 0.0      // total at the last persist (P8)
    /// True when this state was decoded from JSON that carries the v88
    /// trip keys. A pre-v88 persisted ride has none: reconcile() must
    /// not fabricate a record for it (Android's has("tripTotalM")
    /// guard). Not itself persisted — toJSON always emits the keys.
    var tripFieldsPresent = true

    init() {}

    init(json: [String: Any]) {
        page = json["page"] as? String ?? "am"
        tab = json["tab"] as? String ?? "am"
        topic = json["topic"] as? String ?? ""
        fbBase = json["fbBase"] as? String ?? ""
        fbPath = json["fbPath"] as? String ?? ""
        deviceId = json["deviceId"] as? String ?? ""
        deviceLabel = json["deviceLabel"] as? String ?? ""
        if let ms = json["myStop"] as? [String: Any] {
            myStopAm = ms["am"] as? String ?? ""
            myStopPm = ms["pm"] as? String ?? ""
        }
        if let d = json["homeLat"] as? Double {
            homeLat = d
        } else if let i = json["homeLat"] as? Int {
            homeLat = Double(i)
        }
        if let d = json["homeLng"] as? Double {
            homeLng = d
        } else if let i = json["homeLng"] as? Int {
            homeLng = Double(i)
        }
        walkPhase = json["walkPhase"] as? Bool ?? false
        followerOn = json["followerOn"] as? Bool ?? true
        sound = json["sound"] as? Bool ?? false
        if let d = json["snapDistance"] as? Double {
            snapDistance = d
        } else if let i = json["snapDistance"] as? Int {
            snapDistance = Double(i)
        }
        schedEnabled = json["schedEnabled"] as? Bool ?? false
        slcEnabled = json["slcEnabled"] as? Bool ?? true
        refreshEnabled = json["refreshEnabled"] as? Bool ?? true
        schedOn1 = json["schedOn1"] as? Int ?? 480
        schedOff1 = json["schedOff1"] as? Int ?? 600
        schedOn2 = json["schedOn2"] as? Int ?? 930
        schedOff2 = json["schedOff2"] as? Int ?? 1110
        schedWeekdaysOnly = json["schedWeekdaysOnly"] as? Bool ?? true
        scheduledRide = json["scheduledRide"] as? Bool ?? false
        slcStarted = json["slcStarted"] as? Bool ?? false
        startTrigger = json["startTrigger"] as? String ?? ""
        rideId = json["rideId"] as? String ?? ""
        if let v = json["startedAt"] as? Int {
            startedAt = v
        } else if let v = json["startedAt"] as? Double {
            startedAt = Int(v)
        }
        startSource = json["startSource"] as? String ?? ""
        routeFingerprint = json["routeFingerprint"] as? String ?? ""
        if let v = json["revision"] as? Int {
            revision = v
        } else if let v = json["revision"] as? Double {
            revision = Int(v)
        }
        ended = json["ended"] as? Bool ?? false
        if let v = json["endedAt"] as? Int {
            endedAt = v
        } else if let v = json["endedAt"] as? Double {
            endedAt = Int(v)
        }
        endReason = json["endReason"] as? String ?? ""
        ending = json["ending"] as? Bool ?? false
        // Missing field (v41-persisted ride) -> credit available.
        recoveryCreditAvailable = json["recoveryCreditAvailable"] as? Bool ?? true
        completed = json["completed"] as? Bool ?? false
        // v88 Trip Summary state (absent keys -> a pre-v88 ride: zeroed,
        // and tripFieldsPresent stays false so no record is fabricated).
        tripFieldsPresent = json["tripTotalM"] != nil
        if let v = json["tripTotalM"] as? Double {
            tripTotalM = v
        } else if let v = json["tripTotalM"] as? Int {
            tripTotalM = Double(v)
        }
        if let v = json["tripAnchorLat"] as? Double {
            tripAnchorLat = v
        } else if let v = json["tripAnchorLat"] as? Int {
            tripAnchorLat = Double(v)
        }
        if let v = json["tripAnchorLng"] as? Double {
            tripAnchorLng = v
        } else if let v = json["tripAnchorLng"] as? Int {
            tripAnchorLng = Double(v)
        }
        tripHasAnchor = json["tripHasAnchor"] as? Bool ?? false
        tripHasFix = json["tripHasFix"] as? Bool ?? false
        tripOnBusTaken = json["tripOnBusTaken"] as? Bool ?? false
        if let v = json["tripOffsetM"] as? Double {
            tripOffsetM = v
        } else if let v = json["tripOffsetM"] as? Int {
            tripOffsetM = Double(v)
        }
        if let v = json["tripSumStartTs"] as? Int {
            tripSumStartTs = v
        } else if let v = json["tripSumStartTs"] as? Double {
            tripSumStartTs = Int(v)
        }
        if let v = json["tripDelaySec"] as? Int {
            tripDelaySec = v
        } else if let v = json["tripDelaySec"] as? Double {
            tripDelaySec = Int(v)
        }
        tripHasDelay = json["tripHasDelay"] as? Bool ?? false
        tripWritten = json["tripWritten"] as? Bool ?? false
        if let v = json["tripPersistMarkM"] as? Double {
            tripPersistMarkM = v
        } else if let v = json["tripPersistMarkM"] as? Int {
            tripPersistMarkM = Double(v)
        }
        if let ms = json["completedAt"] as? Double {
            completedAt = Date(timeIntervalSince1970: ms / 1000)
        } else if let ms = json["completedAt"] as? Int {
            completedAt = Date(timeIntervalSince1970: Double(ms) / 1000)
        }
        if let arr = json["stops"] as? [[String: Any]] {
            stops = arr.enumerated().map { RideStop(json: $0.element, index: $0.offset) }
        }
    }

    func toJSON() -> [String: Any] {
        return [
            "page": page,
            "tab": tab,
            "topic": topic,
            "fbBase": fbBase,
            "fbPath": fbPath,
            "deviceId": deviceId,
            "deviceLabel": deviceLabel,
            "myStop": ["am": myStopAm, "pm": myStopPm],
            "homeLat": homeLat,
            "homeLng": homeLng,
            "walkPhase": walkPhase,
            "followerOn": followerOn,
            "sound": sound,
            "snapDistance": snapDistance,
            "schedEnabled": schedEnabled,
            "slcEnabled": slcEnabled,
            "refreshEnabled": refreshEnabled,
            "schedOn1": schedOn1,
            "schedOff1": schedOff1,
            "schedOn2": schedOn2,
            "schedOff2": schedOff2,
            "schedWeekdaysOnly": schedWeekdaysOnly,
            "scheduledRide": scheduledRide,
            "slcStarted": slcStarted,
            "startTrigger": startTrigger,
            "rideId": rideId,
            "startedAt": startedAt,
            "startSource": startSource,
            "routeFingerprint": routeFingerprint,
            "revision": revision,
            "ended": ended,
            "endedAt": endedAt,
            "endReason": endReason,
            "ending": ending,
            "recoveryCreditAvailable": recoveryCreditAvailable,
            "completed": completed,
            "completedAt": completedAt.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull(),
            // v88 Trip Summary state — written always, so pre-v88 states
            // are distinguishable by the absence of these keys.
            "tripTotalM": tripTotalM,
            "tripAnchorLat": tripAnchorLat,
            "tripAnchorLng": tripAnchorLng,
            "tripHasAnchor": tripHasAnchor,
            "tripHasFix": tripHasFix,
            "tripOnBusTaken": tripOnBusTaken,
            "tripOffsetM": tripOffsetM,
            "tripSumStartTs": tripSumStartTs,
            "tripDelaySec": tripDelaySec,
            "tripHasDelay": tripHasDelay,
            "tripWritten": tripWritten,
            "tripPersistMarkM": tripPersistMarkM,
            "stops": stops.map { $0.toJSON() }
        ]
    }

    /// Route fingerprint (must match Android exactly): FNV-1a 64-bit over
    /// the UTF-8 bytes of page + one "label|name|lat6|lng6" line per stop,
    /// lines joined by "\n", rendered as 16 lowercase hex digits.
    func computeFingerprint() -> String {
        var lines: [String] = [page]
        for s in stops {
            lines.append(s.label + "|" + s.name + "|"
                + String(format: "%.6f", s.lat) + "|"
                + String(format: "%.6f", s.lng))
        }
        var h: UInt64 = 14695981039346656037
        for b in lines.joined(separator: "\n").utf8 {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return String(format: "%016llx", h)
    }
}

/// Persists the active ride to an atomically-written file in Application
/// Support (Phase 1 durability move off UserDefaults). Loads fall back to
/// the legacy UserDefaults value written by older builds when no file
/// exists yet, so a ride in progress during the upgrade still restores.
/// clear() removes both.
enum RideStore {
    private static let key = "stcecilia_ride_state"

    private static var fileURL: URL? {
        guard let dir = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true) else { return nil }
        return dir.appendingPathComponent(key + ".json")
    }

    static func save(_ ride: RideState) {
        guard let data = try? JSONSerialization.data(withJSONObject: ride.toJSON()),
              let url = fileURL else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> RideState? {
        if let url = fileURL, FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return decode(data)
        }
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return decode(data)
    }

    private static func decode(_ data: Data) -> RideState? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stops = obj["stops"] as? [[String: Any]], !stops.isEmpty else {
            return nil
        }
        return RideState(json: obj)
    }

    static func clear() {
        if let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// True when persisted bytes exist (file or legacy UserDefaults),
    /// even if they no longer decode — reconcile() quarantines that case.
    static func storedDataExists() -> Bool {
        if let url = fileURL, FileManager.default.fileExists(atPath: url.path) {
            return true
        }
        return UserDefaults.standard.data(forKey: key) != nil
    }
}

/// Persists the most recent ENDED ride (Phase 2), same atomic-file pattern
/// as RideStore. An ended ride is terminal but not completed: statusJson()
/// serves it so the page can render the ended snapshot until a fresh ride
/// starts (fresh starts clear it) or stopRide() clears it.
enum EndedStore {
    private static let key = "stcecilia_ended_state"

    private static var fileURL: URL? {
        guard let dir = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true) else { return nil }
        return dir.appendingPathComponent(key + ".json")
    }

    static func save(_ ride: RideState) {
        guard let data = try? JSONSerialization.data(withJSONObject: ride.toJSON()),
              let url = fileURL else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> RideState? {
        if let url = fileURL, FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return decode(data)
        }
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return decode(data)
    }

    private static func decode(_ data: Data) -> RideState? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stops = obj["stops"] as? [[String: Any]], !stops.isEmpty else {
            return nil
        }
        return RideState(json: obj)
    }

    static func clear() {
        if let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// v88: persists the frozen Trip Summary record — the exact payload
/// written to trips/<deviceId>/<yyyy-MM-dd>/<rideId> — as the phone
/// card's source (B1/D8). Same atomic-file pattern as RideStore /
/// EndedStore. Written by EVERY ending; cleared when a new ride is
/// stamped; replaced only by a record with a later endTs, so an older
/// ride's late write can't clobber a newer card. Deliberately NOT
/// cleared by stopRide() or the completed-state expiry: the card
/// outlives every ending until the next ride starts.
///
/// v89 (P1, stub phone-card parity): the replace rule is tier-aware,
/// mirroring the followers' two-tier preference so phone and follower
/// keep showing the same ride. A Tier B (stub) record never replaces
/// a Tier A (real-ride) card in the same contest (same Toronto
/// start-day dateKey + same route); within a tier the later endTs
/// wins; cross-contest keeps the endTs rule. The tier-aware clear at
/// ride start (clearForRideStart) retains a Tier A card so the store
/// guard has something to defend, and the snapshot attach gating
/// (!active) keeps the retained card off screen during rides. A lone
/// stub (no Tier A stored) still stores and shows — the B-A1 couch
/// proof is unaffected. The contest dateKey (the ride's Toronto
/// START day, P11) and route are persisted beside the payload at
/// store time; the guard never derives the date from the payload's
/// D13-adjusted startTs.
enum TripSummaryStore {
    private static let key = "stcecilia_trip_summary"

    private static var fileURL: URL? {
        guard let dir = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true) else { return nil }
        return dir.appendingPathComponent(key + ".json")
    }

    private static func intVal(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let i = v as? Int { return i }
        if let d = v as? Double { return Int(d) }
        return 0
    }

    private static func endTs(of payload: [String: Any]) -> Int {
        return intVal(payload["endTs"])
    }

    /// Toronto day key for the legacy-payload migration fallback
    /// only (StC has no bare torontoTimeZone helper — the calendar
    /// is built inline, the LocationTracker torontoCalendar shape).
    private static func legacyDayKey(_ epochMs: Int) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Toronto")!
        let c = cal.dateComponents([.year, .month, .day],
                                   from: Date(timeIntervalSince1970: Double(epochMs) / 1000))
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// The shared two-tier rule (one definition across followers and
    /// card stores): Tier A = a real ride — not an SLC abandon, and
    /// substance of >= 180 s or >= 250 m, with a 60 s / 100 m floor
    /// for natural completions. distM null/absent counts as 0 for
    /// tiering; duration still carries GPS-failure rides.
    static func isTierA(_ payload: [String: Any]) -> Bool {
        let endReason = payload["endReason"] as? String ?? ""
        if endReason == "slc-abandon" { return false }
        let durationSec = Double(max(0, endTs(of: payload) - intVal(payload["startTs"]))) / 1000.0
        let distM = intVal(payload["distM"])
        if durationSec >= 180 || distM >= 250 { return true }
        let natural = endReason == "route-complete" || endReason == "got-off"
            || endReason == "skip-final" || endReason == "schedule-override"
        return natural && (durationSec >= 60 || distM >= 100)
    }

    /// The stored card with its contest identity. Legacy v88 files
    /// hold the bare payload: their contest derives from the
    /// payload (route + startTs day) as a one-time migration
    /// fallback; every v89 store persists both explicitly.
    private struct Card {
        var payload: [String: Any]
        var dateKey: String
        var route: String
    }

    private static func loadCard() -> Card? {
        guard let obj = loadRaw() else { return nil }
        if let payload = obj["payload"] as? [String: Any] {
            return Card(payload: payload,
                        dateKey: obj["dateKey"] as? String ?? "",
                        route: obj["route"] as? String ?? (payload["route"] as? String ?? ""))
        }
        // Legacy bare payload (pre-v89 store file).
        return Card(payload: obj,
                    dateKey: legacyDayKey(intVal(obj["startTs"])),
                    route: obj["route"] as? String ?? "")
    }

    static func store(_ rec: [String: Any], dateKey: String) {
        let route = rec["route"] as? String ?? ""
        if let stored = loadCard() {
            let sameContest = stored.dateKey == dateKey && stored.route == route
            let storedA = isTierA(stored.payload)
            let incomingA = isTierA(rec)
            if sameContest {
                if storedA && !incomingA { return }
                if !(incomingA && !storedA) && endTs(of: stored.payload) > endTs(of: rec) { return }
            } else if endTs(of: stored.payload) > endTs(of: rec) { return }
        }
        let wrapper: [String: Any] = [
            "v": 1,
            "dateKey": dateKey,
            "route": route,
            "payload": rec
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: wrapper),
              let url = fileURL else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> [String: Any]? {
        return loadCard()?.payload
    }

    /// Tier-aware clear at ride start (P1): a Tier A card survives
    /// the stamp (the store guard defends it; attach gating hides it
    /// during the ride); a Tier B or absent card clears as before.
    static func clearForRideStart() {
        if let stored = loadCard(), isTierA(stored.payload) { return }
        clear()
    }

    private static func loadRaw() -> [String: Any]? {
        if let url = fileURL, FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return decode(data)
        }
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return decode(data)
    }

    private static func decode(_ data: Data) -> [String: Any]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return nil }
        return dict
    }

    static func clear() {
        if let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// v89 (P3): one-slot durable pending trip record. writeTripRecord
/// persists the frozen record here BEFORE its PUT and clears the
/// slot only on HTTP 200, so a process death mid-PUT can no longer
/// lose the ride's record permanently (tripWritten is already
/// persisted by then, and reconcile skips written rides). The retry
/// re-PUTs the identical record under the same rideId — idempotent.
/// The stored base/path ride along because the ride that produced
/// the record may be gone by retry time; they live only in this
/// app-private file and are never logged.
enum TripPendingStore {
    private static let key = "stcecilia_trip_pending"

    private static var fileURL: URL? {
        guard let dir = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true) else { return nil }
        return dir.appendingPathComponent(key + ".json")
    }

    static func save(rideId: String, base: String, path: String, payload: [String: Any]) {
        let rec: [String: Any] = [
            "rideId": rideId,
            "base": base,
            "path": path,
            "payload": payload
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: rec),
              let url = fileURL else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> (rideId: String, base: String, path: String, payload: [String: Any])? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rideId = obj["rideId"] as? String, !rideId.isEmpty,
              let base = obj["base"] as? String, !base.isEmpty,
              let path = obj["path"] as? String, !path.isEmpty,
              let payload = obj["payload"] as? [String: Any] else {
            return nil
        }
        return (rideId, base, path, payload)
    }

    /// Clears the slot only when it still holds this ride's record —
    /// a late 200 for an older ride must not clear a newer pending.
    static func clear(rideId: String) {
        if let pending = load(), pending.rideId == rideId, let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

func haversine(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
    let R = 6371000.0
    let dLat = (lat2 - lat1) * .pi / 180.0
    let dLon = (lon2 - lon1) * .pi / 180.0
    let a = sin(dLat / 2) * sin(dLat / 2)
        + cos(lat1 * .pi / 180.0) * cos(lat2 * .pi / 180.0)
        * sin(dLon / 2) * sin(dLon / 2)
    return 2 * R * asin(sqrt(a))
}

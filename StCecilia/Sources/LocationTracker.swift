import Foundation
import CoreLocation
import UserNotifications
import AudioToolbox
import UIKit

/// Owns background GPS tracking, arrival detection, alert sound/vibration,
/// follower ntfy pushes and local notifications.
/// Port of Android's TrackingService (foreground service + wake lock).
/// On iOS the UIBackgroundModes=location capability keeps updates flowing
/// with the screen off — no wake lock concept exists.
final class LocationTracker: NSObject {
    static let shared = LocationTracker()

    private let manager = CLLocationManager()
    private var ride: RideState?
    // v48: Tier-2 confirmation counters are PER STOP (look-ahead R1/Q9):
    // a stop keeps the count it earns while it is the following stop when
    // it becomes current; a non-qualifying fix resets only that stop's
    // count (R4). Sized to the ride's stops by ensureNearCounts(ride:).
    private var nearCounts: [Int] = []
    // v61: My Home Stop — the home point's own Tier-2 counter + latch.
    private var homeNearCount = 0
    private var homeArrived = false
    // Live Tracker (v50): position-writer cadence state, keyed to the
    // ride so any start path (manual, scheduled, restored) re-arms it.
    private var posRideId = ""
    private var posLastLat = 0.0
    private var posLastLng = 0.0
    private var posLastSend = Date.distantPast
    private var posSentThisRide = false
    // v53: terminal guard — set by markPositionInactive; once a ride
    // has ended, no active send may follow its inactive mark (the
    // final fix's own funnel pass included). Cleared in the
    // ride-id reset block below when a new ride appears.
    private var posRideEnded = false
    // v51: last accuracy-passing fix (the heartbeat timer's payload)
    // + the timer itself, keyed to the ride like the cadence state.
    private var posGoodLat = 0.0
    private var posGoodLng = 0.0
    private var posGoodAcc = 0.0
    private var posGoodTime = Date.distantPast
    // v56: speed (m/s) of the last accuracy-passing fix, taken from
    // the fix itself; negative = that fix carried no valid speed.
    // posPendingSpeedMs is set by handleLocation just before the
    // position write, from the CLLocation it is processing.
    private var posGoodSpeedMs = -1.0
    private var posPendingSpeedMs = -1.0
    private var posTimer: DispatchSourceTimer?
    private var posTimerRideId = ""
    /// v46: stamp (Toronto day + minute) of the last off-stop tick
    /// evaluation, so the location tick checks at most once a minute.
    private var lastOffCheckStamp = ""
    private var pendingConfig: String?
    // v55: SLC auto-start (PM fence; v64 adds the AM walk test). Own location manager + delegate,
    // so the ride-critical location path stays byte-untouched.
    private let slcManager = CLLocationManager()
    private var slcDelegate: SlcLocationDelegate?
    private var slcArmed = false
    private var slcEvaluating = false
    private var slcCollecting = false
    private var slcBestFix: CLLocation?
    private var slcCollectDeadline: DispatchWorkItem?
    // v64: which page the in-flight collection is judging ("pm" =
    // the v55 fence; "am" = the walk test), plus the AM walk test's
    // speed evidence gathered during the collection (usable fixes
    // only: accuracy <= 250 m; speeds in m/s, negative = invalid).
    private var slcEvalPage = "pm"
    private var slcMaxSpeed = -1.0
    private var slcSawWalk = false
    /// v55: one-shot flag — set by the evaluator immediately before
    /// it calls handleScheduleTap; consumed (and cleared) in
    /// createFreshRide, which stamps the new ride's slcStarted.
    private var pendingSlcStart = false
    /// v87: one-shot trigger token for the next fresh ride (spec
    /// A2/A3): set by the auto-start origins (SLC evaluator,
    /// geofence, refresh start, panel remote) immediately before
    /// the start call; consumed (and cleared) when the fresh ride
    /// is stamped, into the ride's startTrigger. Empty = derive
    /// from `scheduled` ("open" / "manual").
    private var pendingStartTrigger = ""
    /// v87: which wake is running the current SLC evaluation:
    /// "slc" (a significant-change delivery) or a geofence token.
    /// Captured (and reset) at the top of slcFinishCollect.
    private var slcWakeSource = "slc"
    /// v87: the two AM geofence regions (home exit + stop enter),
    /// registered while SLC is armed and a home point + an AM
    /// My Stop exist in the stored AM config (spec B1/B5).
    private var homeRegion: CLCircularRegion?
    private var stopRegion: CLCircularRegion?
    /// v87: the fix the current background-refresh cycle's check-in
    /// collection produced (the refresh-start veto judges it, B3).
    private var refreshFix: CLLocation?
    /// v55 amendment: true when this process was launched in the
    /// background state — the launch activation check then logs its
    /// verdict but never fires and never consumes an occurrence.
    var launchDeferred = false
    /// v56: true while a ride is live (not ended / not completed).
    var hasLiveRide: Bool {
        if let r = ride { return !r.ended && !r.completed }
        return false
    }
    // v56: idle check-in writer state — an in-flight collection
    // guard, the config captured at attempt time, the last
    // successful write (90 s cross-trigger dedupe), a stashed SLC
    // triggering fix, and a flag noting an SLC batch arrived while
    // a check-in collection owned the SLC manager (the wake is
    // re-run once after the collection ends).
    private var chkCollecting = false
    private var chkBestFix: CLLocation?
    private var chkDeadline: DispatchWorkItem?
    private var chkSource = ""
    private var chkCfg: RideState?
    private var chkCompletion: (() -> Void)?
    private var chkSawSlcBatch = false
    private var chkLastWriteAt = Date.distantPast
    private var slcTriggerFix: CLLocation?
    // Phase 4 ENABLE: one-stop restore recovery evaluation.
    // Armed ONLY in restore() when a persisted ride resumes after
    // process death; evaluated once (immediately for the final-stop /
    // no-established-position cases, otherwise on the first FRESH
    // fix) and writes one RECOVERY log line. On a progression verdict
    // with credit available it applies ONE silent skip of stop N
    // (verdict=advanced); it never sends ntfy for that skip.
    private var recoveryArmed = false
    /// v48 (R3): set by didUpdateLocations when the recovery one-shot
    /// actually judged the fix it is about to hand to handleLocation;
    /// the look-ahead reads it and sits that fix out.
    private var recoveryJudgedThisFix = false
    private var recoveryRideId = ""
    private var recoveryNextIdx = -1
    private var recoveryFollowingIdx = -1
    // On-bus detection (AM only)
    private var checkpointProgress: [Int: Int] = [:]
    private var lastCpLogAt: Date = .distantPast
    private var onBusStop: String? = nil
    // On-bus detection checkpoints (AM only): 3 per stop at 50/100/150m
    // Format: (stopIdx, seq, lat, lng)
    private static let amCheckpoints: [(Int, Int, Double, Double)] = [
        (0, 0, 43.497995, -79.720251),
        (0, 1, 43.497681, -79.719806),
        (0, 2, 43.497368, -79.719362),
        (1, 0, 43.497841, -79.720032),
        (1, 1, 43.497527, -79.719588),
        (1, 2, 43.497214, -79.719144),
        (2, 0, 43.497267, -79.71922),
        (2, 1, 43.496935, -79.718807),
        (2, 2, 43.496498, -79.718691),
        (3, 0, 43.496583, -79.718701),
        (3, 1, 43.496377, -79.719042),
        (3, 2, 43.496341, -79.71966),
        (4, 0, 43.496396, -79.718709),
        (4, 1, 43.49636, -79.719326),
        (4, 2, 43.496326, -79.719892),
        (5, 0, 43.496357, -79.719386),
        (5, 1, 43.496323, -79.719951),
        (5, 2, 43.496179, -79.720497),
        (6, 0, 43.496286, -79.720343),
        (6, 1, 43.49592, -79.720667),
        (6, 2, 43.495513, -79.720933),
        (7, 0, 43.495831, -79.720725),
        (7, 1, 43.495425, -79.720991),
        (7, 2, 43.495124, -79.721188),
    ]

    // MARK: - Diagnostic logging (viewable from the web page's Logs panel)
    private var nativeLogs: [String] = []
    private var lastGpsLogAt: Date = .distantPast
    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private func nativeLog(_ cat: String, _ msg: String) {
        restoreLogsIfNeeded()
        let ts = Self.logTimeFormatter.string(from: Date())
        nativeLogs.append("[\(ts)] [\(cat)] \(msg)")
        if nativeLogs.count > 5000 { nativeLogs.removeFirst(nativeLogs.count - 5000) }
        logLinesSinceFlush += 1
        flushLogsIfDue()
    }

    /// Joined log text for the WebView via NativeBridge.getNativeLogs().
    func nativeLogsText() -> String {
        restoreLogsIfNeeded()
        return nativeLogs.joined(separator: "\n")
    }

    /// v48: line count of the (restored) buffer, for the chunked
    /// bridge pull — the 5,000-line buffer is too large for one
    /// prompt() return trip.
    func nativeLogsCount() -> Int {
        restoreLogsIfNeeded()
        return nativeLogs.count
    }

    /// v48: one chunk of the buffer (oldest first) for the shim's
    /// sliced getNativeLogs.
    func nativeLogsChunk(from: Int, count: Int) -> [String] {
        restoreLogsIfNeeded()
        if from < 0 || from >= nativeLogs.count { return [] }
        return Array(nativeLogs[from..<min(nativeLogs.count, from + count)])
    }

    func clearNativeLogs() {
        restoreLogsIfNeeded()
        nativeLogs.removeAll()
        if let url = Self.logFileURL { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: - v47 log persistence (app-private file; survives process death)

    private var logsRestored = false
    private var logLinesSinceFlush = 0
    private var lastLogFlushAt: Date = .distantPast

    private static var logFileURL: URL? {
        let fm = FileManager.default
        guard let dir = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return dir.appendingPathComponent("nativelogs.txt")
    }

    private func restoreLogsIfNeeded() {
        if logsRestored { return }
        logsRestored = true
        guard let url = Self.logFileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        // File lines predate anything this process has logged.
        nativeLogs = Array(lines.suffix(5000)) + nativeLogs
        if nativeLogs.count > 5000 { nativeLogs.removeFirst(nativeLogs.count - 5000) }
    }

    private func flushLogsIfDue(force: Bool = false) {
        if !force && logLinesSinceFlush < 50 && Date().timeIntervalSince(lastLogFlushAt) < 5 { return }
        logLinesSinceFlush = 0
        lastLogFlushAt = Date()
        guard let url = Self.logFileURL else { return }
        try? nativeLogs.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// ScheduleManager has no log buffer of its own; route its lines here
    /// (main-thread safe: notification callbacks arrive on other queues).
    func schedLog(_ msg: String) {
        if Thread.isMainThread {
            nativeLog("SCHED", msg)
        } else {
            DispatchQueue.main.async { [weak self] in self?.nativeLog("SCHED", msg) }
        }
    }

    /// LiveActivityManager's log route (same pattern as schedLog).
    func liveLog(_ msg: String) {
        if Thread.isMainThread {
            nativeLog("LIVE", msg)
        } else {
            DispatchQueue.main.async { [weak self] in self?.nativeLog("LIVE", msg) }
        }
    }

    /// v89 (F1): LogUploader's outcome line. nativeLog is
    /// main-thread-only by convention, so hop like schedLog — and
    /// force-flush after the write: the outcome line is the durable
    /// evidence of the send, and a kill inside the 50-line/5 s flush
    /// window must not lose it while the settle still succeeds.
    func logUploadOutcomeLog(_ msg: String) {
        if Thread.isMainThread {
            nativeLog("SYS", msg)
            flushLogsIfDue(force: true)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.nativeLog("SYS", msg)
                self?.flushLogsIfDue(force: true)
            }
        }
    }

    /// v89: tells the page a native log-upload outcome landed so it
    /// drains + settles now instead of at the next snapshot. Same
    /// guarded-eval pattern as nativeFinished; a no-op when the page
    /// is absent (the outcome file waits for the load drain).
    func nudgeLogSendOutcome() {
        if Thread.isMainThread {
            jsEval?("if (typeof nativeLogSendOutcome === 'function') { try { nativeLogSendOutcome(); } catch(e){} }")
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.jsEval?("if (typeof nativeLogSendOutcome === 'function') { try { nativeLogSendOutcome(); } catch(e){} }")
            }
        }
    }

    /// Set by ViewController: evaluates JS in the page.
    var jsEval: ((String) -> Void)?
    /// Called when a permission-deferred ride auto-starts.
    var onAutoStarted: (() -> Void)?
    /// Tab requested by tapping a schedule notification.
    var pendingScheduledTab: String?

    /// Quiet local ride-start confirmation (first GPS fix, with
    /// accuracy). One fixed identifier, so a new ride's notification
    /// replaces the previous one instead of stacking.
    static let startNotificationID = "stc.ride.start"
    private var startNotificationPending = false
    /// Accuracy (rounded m) the posted start note currently shows;
    /// a later fix that beats it re-posts the note (same identifier).
    private var startNotificationShownAccuracy: Int? = nil

    var isTracking: Bool { ride != nil }

    var hasBackgroundPermission: Bool {
        CLLocationManager.authorizationStatus() == .authorizedAlways
    }

    private override init() {
        super.init()
        // v56: battery level for check-in records (unknown = omitted).
        UIDevice.current.isBatteryMonitoringEnabled = true
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        manager.activityType = .automotiveNavigation
        // Setting this without the 'location' UIBackgroundModes key throws
        // NSException and kills the app at launch — guard it.
        let bgModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if bgModes.contains("location") {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.pausesLocationUpdatesAutomatically = false
        if #available(iOS 11.0, *) {
            manager.showsBackgroundLocationIndicator = true
        }
        // v55: the SLC manager — same background-location guard as the
        // ride manager (continuous fixes during the 20 s fence window
        // are background updates too).
        let slcDel = SlcLocationDelegate()
        slcDel.onLocations = { [weak self] locs in self?.slcLocations(locs) }
        slcDel.onFailure = { [weak self] in self?.slcFixFailed() }
        slcDel.onRegion = { [weak self] id, entered in self?.slcRegionEvent(identifier: id, entered: entered) }
        slcDel.onRegionState = { [weak self] region, inside in self?.slcRegionDetermined(region: region, inside: inside) }
        slcDel.onRegionFail = { [weak self] id in self?.nativeLog("SLC", "geofence monitoring failed id=\(id)") }
        slcDelegate = slcDel
        slcManager.delegate = slcDel
        slcManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        slcManager.pausesLocationUpdatesAutomatically = false
        if bgModes.contains("location") {
            slcManager.allowsBackgroundLocationUpdates = true
        }
    }

    // MARK: - Toronto time helpers (Phase 2)

    private var torontoCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Toronto")!
        return c
    }

    /// "yyyy-MM-dd" in Toronto — lexicographically comparable day key.
    func torontoDayKey(_ date: Date) -> String {
        let c = torontoCalendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Minutes since midnight in Toronto.
    func torontoMinutes(_ date: Date) -> Int {
        let c = torontoCalendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    /// v88: seconds since Toronto midnight (Minutes Behind measurements).
    private func torontoSecondsOfDay(_ date: Date) -> Int {
        let c = torontoCalendar.dateComponents([.hour, .minute, .second], from: date)
        return (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
    }

    private func id8(_ r: RideState) -> String {
        return String(r.rideId.prefix(8))
    }

    private func removeStartNote() {
        startNotificationPending = false
        startNotificationShownAccuracy = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.startNotificationID])
    }

    /// Teardown of the in-memory ride only (no store changes): used by
    /// reconcile / schedule-override paths after they settle the stores.
    private func teardownInMemory(_ subject: RideState) {
        guard ride === subject else { return }
        // Live Tracker (v50): every in-memory teardown ends a ride —
        // retire its position record too.
        markPositionInactive(ride: subject)
        ride = nil
        nearCounts = []
        manager.stopUpdatingLocation()
        removeStartNote()
    }

    func pushSyncIfActive() {
        if ride != nil { pushSync(toast: nil) }
    }

    // ---- Live Tracker (v50): position writer ----
    // Streams this phone's live position to the Firebase Realtime
    // Database during a ride so the follower pages can glide their bus
    // dot. Fire-and-forget, called AFTER arrival and on-bus processing
    // — the event pipeline never reads or waits on it. Gated on
    // followerOn, like every ntfy send. Cadence (decided 2026-10-26):
    // send when moved >=25m AND >=5s since the last send, or >=100m
    // moved (immediate), or 30s heartbeat. Fixes with accuracy worse
    // than 100m are skipped entirely (the followers ignore them
    // anyway; this keeps the cadence anchor honest). fbBase/fbPath
    // arrive with the page config; the path is a secret — the URL is
    // never logged.
    private func maybeSendPosition(lat: Double, lng: Double, accuracy: Double, ride r: RideState) {
        if r.rideId != posRideId {
            posRideId = r.rideId
            posSentThisRide = false
            posRideEnded = false
            posLastSend = Date.distantPast
            posGoodTime = Date.distantPast
            posGoodSpeedMs = -1
            armPosTimer(rideId: r.rideId)
        }
        // v53: a marked ride sends nothing more — not even this fix.
        if posRideEnded { return }
        guard r.followerOn, !r.fbBase.isEmpty, !r.fbPath.isEmpty, !r.deviceId.isEmpty else { return }
        guard accuracy <= 100 else { return }
        let now = Date()
        // v51: cache every acceptable fix for the heartbeat timer.
        posGoodLat = lat
        posGoodLng = lng
        posGoodAcc = accuracy
        posGoodTime = now
        posGoodSpeedMs = posPendingSpeedMs
        let dist = posSentThisRide ? haversine(lat1: posLastLat, lon1: posLastLng, lat2: lat, lon2: lng) : 0
        let dt = posSentThisRide ? now.timeIntervalSince(posLastSend) : Double.infinity
        let due = !posSentThisRide || dist >= 100 || (dist >= 25 && dt >= 5) || dt >= 30
        guard due else { return }
        posLastLat = lat
        posLastLng = lng
        posLastSend = now
        posSentThisRide = true
        var body: [String: Any] = [
            "tag": r.deviceId,
            "label": r.deviceLabel,
            "route": r.tab,
            "lat": lat,
            "lng": lng,
            "acc": Int(accuracy.rounded()),
            "ts": Int(now.timeIntervalSince1970 * 1000),
            "active": true,
        ]
        // v56: writer-reported speed (km/h, whole) from the fix;
        // an invalid fix speed omits the field entirely.
        let spdKmh: Int? = posPendingSpeedMs >= 0 ? Int((posPendingSpeedMs * 3.6).rounded()) : nil
        if let s = spdKmh { body["spd"] = s }
        let spdLog = spdKmh.map { String($0) } ?? "-"
        FirebaseClient.put(base: r.fbBase, path: r.fbPath, tag: r.deviceId, body: body) { [weak self] code in
            DispatchQueue.main.async {
                self?.nativeLog("POS", "put (\(code ?? -1)) dist=\(Int(dist.rounded()))m dt=\(dt == .infinity ? -1 : Int(dt))s spd=\(spdLog)")
            }
        }
    }

    // v51: 30 s heartbeat timer. The cadence heartbeat used to be
    // evaluated only per delivered fix; a still phone delivers none
    // (5 m distance filter), so the feed starved and the follower
    // dot went stale whenever the bus sat still. The timer re-sends
    // the last good fix with a fresh timestamp; it re-sends only a
    // fix at most 5 minutes old — past that the dot goes honestly
    // stale. Stopped by markPositionInactive, which every ride-end
    // path already calls.
    private func armPosTimer(rideId: String) {
        if posTimerRideId == rideId, posTimer != nil { return }
        stopPosTimer()
        posTimerRideId = rideId
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "pos.heartbeat"))
        t.schedule(deadline: .now() + 30, repeating: 30)
        t.setEventHandler { [weak self] in
            DispatchQueue.main.async { self?.maybeTimerSend() }
        }
        t.resume()
        posTimer = t
    }

    private func stopPosTimer() {
        posTimer?.cancel()
        posTimer = nil
        posTimerRideId = ""
    }

    private func maybeTimerSend() {
        guard let r = ride, !r.completed, !r.ended, r.rideId == posTimerRideId else { stopPosTimer(); return }
        // v55: SLC abandon — evaluated ABOVE the follower/config
        // guard, so a follower-off phone still abandons its ride.
        if checkSlcAbandon() { return }
        guard r.followerOn, !r.fbBase.isEmpty, !r.fbPath.isEmpty, !r.deviceId.isEmpty else { return }
        guard posGoodTime != Date.distantPast else { return }
        let now = Date()
        let sinceSend = now.timeIntervalSince(posLastSend)
        guard sinceSend >= 30 else { return }
        guard now.timeIntervalSince(posGoodTime) <= 300 else { return }
        posLastLat = posGoodLat
        posLastLng = posGoodLng
        posLastSend = now
        posSentThisRide = true
        var body: [String: Any] = [
            "tag": r.deviceId,
            "label": r.deviceLabel,
            "route": r.tab,
            "lat": posGoodLat,
            "lng": posGoodLng,
            "acc": Int(posGoodAcc.rounded()),
            "ts": Int(now.timeIntervalSince1970 * 1000),
            "active": true,
        ]
        // v56: a heartbeat re-send reports the cached fix's speed
        // while that fix is fresh (<=30 s old); once the fix has
        // aged past that the phone is taken as stopped and the
        // heartbeat reports a real 0. No cached speed at all (the
        // fix carried none) still omits the field.
        let hbSpd: Int? = now.timeIntervalSince(posGoodTime) > 30 ? 0
            : (posGoodSpeedMs >= 0 ? Int((posGoodSpeedMs * 3.6).rounded()) : nil)
        if let s = hbSpd { body["spd"] = s }
        let hbSpdLog = hbSpd.map { String($0) } ?? "-"
        FirebaseClient.put(base: r.fbBase, path: r.fbPath, tag: r.deviceId, body: body) { [weak self] code in
            DispatchQueue.main.async {
                self?.nativeLog("POS", "put (\(code ?? -1)) dist=0m dt=\(Int(sinceSend))s spd=\(hbSpdLog)")
            }
        }
    }

    /// Ride end: mark this device's record inactive so the followers
    /// retire the dot. Idempotent; gated on config presence only.
    private func markPositionInactive(ride r: RideState) {
        posRideEnded = true
        stopPosTimer()
        guard !r.fbBase.isEmpty, !r.fbPath.isEmpty, !r.deviceId.isEmpty else { return }
        posSentThisRide = false
        let body: [String: Any] = [
            "tag": r.deviceId,
            "active": false,
            "ts": Int(Date().timeIntervalSince1970 * 1000),
        ]
        FirebaseClient.put(base: r.fbBase, path: r.fbPath, tag: r.deviceId, body: body) { [weak self] _ in
            DispatchQueue.main.async {
                self?.nativeLog("POS", "marked inactive (ride end)")
            }
        }
    }

    // MARK: - v88 Trip Summary
    // One phone-side computation, one record: the followers and the
    // phone card render trips/<deviceId>/<yyyy-MM-dd>/<rideId>
    // verbatim, so the numbers are identical everywhere (spec D3/D7).
    // The write is gated on config presence only — never on the
    // follower-alerts toggle (P7); alertsOn rides as data (D10).
    // St Cecilia has no timetable, so delaySec stays null (dash) by
    // design (D5).

    /// Follow Me accumulation rule (P2): the anchor is the last
    /// gate-passing fix; a step counts only when longer than the
    /// current fix's accuracy. Called for non-walk ride fixes only
    /// (the walk branch in handleLocation returns first).
    private func tripAccumulate(ride r: RideState, lat: Double, lng: Double, accuracy: Double) {
        if accuracy < 0 || accuracy > 100 { return }
        if r.tripHasAnchor {
            let step = haversine(lat1: r.tripAnchorLat, lon1: r.tripAnchorLng, lat2: lat, lon2: lng)
            if step > accuracy { r.tripTotalM += step }
        }
        r.tripAnchorLat = lat
        r.tripAnchorLng = lng
        r.tripHasAnchor = true
        r.tripHasFix = true
        // P8: event-driven persists plus a 250 m growth persist — a
        // process death restores the counter as of the last persist,
        // never zeroed. Per-fix persistence is rejected.
        if r.tripTotalM - r.tripPersistMarkM >= 250 {
            r.tripPersistMarkM = r.tripTotalM
            if ride === r { persist() }
        }
    }

    /// AM on-bus fire (P3): the D13 offset + start snapshot is
    /// FIRST-fire only, persisted at the fire moment (the caller
    /// persists); the delay re-measures at every fire (the
    /// follower's rule).
    private func tripOnBus(ride r: RideState, departed: RideStop) {
        let now = Date()
        if !r.tripOnBusTaken {
            r.tripOnBusTaken = true
            r.tripOffsetM = r.tripTotalM
            r.tripSumStartTs = Int(now.timeIntervalSince1970 * 1000)
        }
        if let tm = departed.timeMin {
            r.tripDelaySec = torontoSecondsOfDay(now) - tm * 60 - 60
            r.tripHasDelay = true
        }
    }

    /// PM arrival: delay = arrival − scheduled, no allowance; last wins.
    private func tripOnArrival(ride r: RideState, stop: RideStop) {
        if let tm = stop.timeMin {
            r.tripDelaySec = torontoSecondsOfDay(Date()) - tm * 60
            r.tripHasDelay = true
        }
    }

    private func buildTripPayload(ride r: RideState, endReason: String, endTs: Int) -> [String: Any]? {
        guard !r.rideId.isEmpty, r.startedAt != 0 else { return nil }
        var rec: [String: Any] = [
            "app": "stc",
            "route": r.tab == "pm" ? "PM" : "AM",
            "startTs": r.tripSumStartTs > 0 ? r.tripSumStartTs : r.startedAt,
            "endTs": endTs,
            "alertsOn": r.followerOn,
            "endReason": endReason,
        ]
        if r.tripHasFix {
            rec["distM"] = max(0, Int((r.tripTotalM - r.tripOffsetM).rounded()))
        } else {
            rec["distM"] = NSNull()
        }
        if r.tripHasDelay {
            rec["delaySec"] = r.tripDelaySec
        } else {
            rec["delaySec"] = NSNull()
        }
        return rec
    }

    /// The ending write: freeze the record, PUT it, keep it for the
    /// card. Fires exactly once per ride (the written flag, persisted
    /// synchronously by the caller or by the persist below). A
    /// cold-loaded subject whose persisted JSON predates v88 carries
    /// no trip fields and is skipped — no fabricated records
    /// (Android's writeTripRecordFromJson has() guard).
    @discardableResult
    private func writeTripRecord(ride r: RideState, endReason: String) -> Bool {
        if r.tripWritten { return false }
        if ride !== r, !r.tripFieldsPresent { return false }
        guard let rec = buildTripPayload(ride: r, endReason: endReason,
                                         endTs: Int(Date().timeIntervalSince1970 * 1000)) else { return false }
        r.tripWritten = true
        if ride === r { persist() }
        // v89 (P3): an older ride's unlanded record gets its retry
        // before this write takes the one pending slot.
        retryPendingTripRecord(exceptRideId: r.rideId)
        putTripRecord(ride: r, rec: rec)
        TripSummaryStore.store(rec, dateKey: torontoDayKey(Date(timeIntervalSince1970: Double(r.startedAt) / 1000)))
        nativeLog("SYS", "Trip summary written (\(endReason)) ride=\(id8(r))")
        return true
    }

    /// PUT of the frozen record, composed like chkPut (parent path =
    /// fbPath minus its last component). The record's date key is
    /// the ride's Toronto START day, even though D13 moves startTs
    /// to the on-bus time (P11). v89 (P3): the record is persisted
    /// to the pending slot BEFORE the PUT and cleared only on HTTP
    /// 200 — the written flag is already durable by then, so
    /// without the slot a process death mid-PUT would lose the
    /// record for good.
    private func putTripRecord(ride r: RideState, rec: [String: Any]) {
        guard !r.fbBase.isEmpty, !r.fbPath.isEmpty, !r.deviceId.isEmpty else { return }
        let parent = r.fbPath.split(separator: "/").dropLast().joined(separator: "/")
        guard !parent.isEmpty else { return }
        let startDay = torontoDayKey(Date(timeIntervalSince1970: Double(r.startedAt) / 1000))
        let path = parent + "/trips/" + r.deviceId + "/" + startDay
        TripPendingStore.save(rideId: r.rideId, base: r.fbBase, path: path, payload: rec)
        sendPendingTrip(rideId: r.rideId, base: r.fbBase, path: path, payload: rec)
    }

    private func sendPendingTrip(rideId: String, base: String, path: String, payload: [String: Any]) {
        let rid8 = String(rideId.prefix(8))
        FirebaseClient.put(base: base, path: path, tag: rideId, body: payload) { [weak self] code in
            DispatchQueue.main.async {
                if code == 200 {
                    TripPendingStore.clear(rideId: rideId)
                    self?.nativeLog("SYS", "Trip record PUT (200) ride=\(rid8)")
                } else {
                    self?.nativeLog("SYS", "Trip record PUT FAILED code=\(code ?? -1) ride=\(rid8)")
                }
            }
        }
    }

    /// v89 (P3): re-PUTs the pending slot's record (idempotent —
    /// same rideId, same payload). Called at launch (restore) and
    /// before a new ending write takes the slot.
    private func retryPendingTripRecord(exceptRideId: String? = nil) {
        guard let pending = TripPendingStore.load() else { return }
        if let except = exceptRideId, pending.rideId == except { return }
        nativeLog("SYS", "Trip record retry ride=\(String(pending.rideId.prefix(8)))")
        sendPendingTrip(rideId: pending.rideId, base: pending.base, path: pending.path, payload: pending.payload)
    }

    // MARK: - Settings acknowledgment (Phase 2)

    private static let settingsRevKey = "stcecilia_settings_rev"
    private static let settingsAckedKey = "stcecilia_settings_acked"
    private static let settingsTupleKey = "stcecilia_settings_tuple"

    private func settingsSignature(_ cfg: RideState) -> String {
        return [String(cfg.followerOn), String(cfg.sound), cfg.myStopAm, cfg.myStopPm,
                String(cfg.homeLat), String(cfg.homeLng),
                cfg.deviceId, cfg.deviceLabel, String(cfg.schedEnabled),
                String(cfg.schedOn1), String(cfg.schedOff1), String(cfg.schedOn2),
                String(cfg.schedOff2), String(cfg.schedWeekdaysOnly)]
            .joined(separator: "|")
    }

    /// First updateConfig from the page is a handshake (accept + ack);
    /// later changes bump the revision. Unchanged tuples log nothing.
    private func acknowledgeSettings(_ cfg: RideState) {
        let d = UserDefaults.standard
        var rev = d.integer(forKey: Self.settingsRevKey)
        let acked = d.bool(forKey: Self.settingsAckedKey)
        let sig = settingsSignature(cfg)
        let stored = d.string(forKey: Self.settingsTupleKey) ?? ""
        if !acked {
            d.set(true, forKey: Self.settingsAckedKey)
            if sig != stored {
                rev += 1
                d.set(rev, forKey: Self.settingsRevKey)
                d.set(sig, forKey: Self.settingsTupleKey)
            }
            nativeLog("SET", "handshake: page settings accepted rev=\(rev)")
        } else if sig != stored {
            rev += 1
            d.set(rev, forKey: Self.settingsRevKey)
            d.set(sig, forKey: Self.settingsTupleKey)
            nativeLog("SET", "applied rev=\(rev)")
        }
    }

    // MARK: - Reconcile (Phase 2)

    /// Brings stored/in-memory state in line with the unified ride-state
    /// rules. Logs ONLY when it acts (nativeLog "RECON"). Idempotent.
    func reconcile() {
        let now = Date()
        let nowMs = Int(now.timeIntervalSince1970 * 1000)
        // (a) Stored data exists but does not decode -> quarantine it.
        if RideStore.storedDataExists(), RideStore.load() == nil {
            RideStore.clear()
            nativeLog("RECON", "quarantined corrupt state")
        }
        guard let subject = ride ?? RideStore.load() else { return }
        let inMemory = (ride != nil && ride === subject)
        // Housekeeping: an expired completed ride (>=15 min) is dropped
        // silently (moved here from statusJson).
        if subject.completed {
            if let at = subject.completedAt, now.timeIntervalSince(at) >= 60 {
                RideStore.clear()
            }
            return
        }
        if subject.ended { return }
        // Live-ride guard: a live tracked ride (in memory) skips
        // (b),(d),(e) regardless of fix age — a stationary phone may go
        // minutes between fixes while its ride is genuinely still
        // tracking. Cold state is unaffected: at launch restore()
        // reconciles with ride == nil, so inMemory is false there.
        var skipGuarded = false
        if inMemory {
            skipGuarded = true
        }
        // (b) Legacy active ride (no startedAt) -> ended record.
        if !skipGuarded, subject.startedAt == 0 {
            subject.ended = true
            subject.endedAt = nowMs
            subject.endReason = "legacy"
            subject.revision += 1
            EndedStore.save(subject)
            LiveActivityManager.shared.end(rideId: subject.rideId)
            RideStore.clear()
            teardownInMemory(subject)
            nativeLog("SNAP", snapLogLine(ride: subject, state: "ended"))
            nativeLog("RECON", "ended legacy ride (no startedAt)")
            return
        }
        // (c) An interrupted async ending (ending==true) is finalized.
        if subject.ending {
            if firstUnreached(subject) == -1 {
                // v88 (P5): a reconcile-finalized ride writes its record
                // from its persisted fields when the flag is unset.
                writeTripRecord(ride: subject, endReason: "route-complete")
                subject.ending = false
                subject.completed = true
                subject.completedAt = now
                subject.revision += 1
                RideStore.save(subject)
                if subject.scheduledRide { markSchedConsumed(page: subject.tab) }
                LiveActivityManager.shared.endCompleted(ride: subject)
                markPositionInactive(ride: subject)
                nativeLog("SNAP", snapLogLine(ride: subject, state: "completed"))
            } else {
                writeTripRecord(ride: subject, endReason: "ending-finalized") // v88 (P5)
                subject.ending = false
                subject.ended = true
                subject.endedAt = nowMs
                subject.endReason = "ending-finalized"
                subject.revision += 1
                EndedStore.save(subject)
                LiveActivityManager.shared.end(rideId: subject.rideId)
                RideStore.clear()
                teardownInMemory(subject)
                nativeLog("SNAP", snapLogLine(ride: subject, state: "ended"))
            }
            nativeLog("RECON", "finalized interrupted ending ride=\(id8(subject))")
            return
        }
        // (d) Active but every stop reached and not completed -> completed.
        if !skipGuarded, !subject.walkPhase, firstUnreached(subject) == -1 {
            writeTripRecord(ride: subject, endReason: "route-complete") // v88 (P5)
            subject.completed = true
            subject.completedAt = now
            subject.revision += 1
            RideStore.save(subject)
            if subject.scheduledRide { markSchedConsumed(page: subject.tab) }
            LiveActivityManager.shared.endCompleted(ride: subject)
            markPositionInactive(ride: subject)
            nativeLog("SNAP", snapLogLine(ride: subject, state: "completed"))
            nativeLog("RECON", "classified complete ride=\(id8(subject))")
            return
        }
        // (e) Stale rule via the tab's latest schedule window.
        if !skipGuarded, !subject.walkPhase, subject.startedAt != 0 {
            let start = Date(timeIntervalSince1970: Double(subject.startedAt) / 1000)
            let window = ScheduleManager.shared.latestWindow(forTab: subject.tab)
            var reason: String? = nil
            if torontoDayKey(start) < torontoDayKey(now) {
                reason = "prev-day"
            } else if window.off > window.on,
                      torontoMinutes(start) <= window.off,
                      torontoMinutes(now) > window.off,
                      torontoDayKey(start) == torontoDayKey(now) {
                reason = "window-passed"
            }
            if let reason = reason {
                let rid = id8(subject)
                let tab = subject.tab
                RideStore.clear()
                LiveActivityManager.shared.end(rideId: subject.rideId)
                teardownInMemory(subject)
                nativeLog("RECON", "discarded stale ride=\(rid) route=\(tab) reason=\(reason)")
                return
            }
        }
    }

    // MARK: - Bridge API (mirrors Android NativeBridge + TrackingService)

    /// Returns "started" / "permission_needed" / "error", exactly like Android.
    /// Phase 2 check-first start: a live ride is never wiped by a start —
    /// manual starts resume it, scheduled starts resync / re-tag / override
    /// only per the rules below; a fresh ride is created only when no live
    /// ride exists (or a scheduled start overrides a different tab).
    func startRide(configJson: String?, scheduled: Bool = false) -> String {
        let trig = pendingStartTrigger.isEmpty ? (scheduled ? "open" : "manual") : pendingStartTrigger
        nativeLog("SYS", "startRide scheduled=\(scheduled) trigger=\(trig)")
        guard let configJson = configJson, !configJson.isEmpty,
              let data = configJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            nativeLog("SYS", "startRide: invalid config -> error")
            return "error"
        }
        let cfg = RideState(json: obj)
        switch CLLocationManager.authorizationStatus() {
        case .notDetermined:
            nativeLog("SYS", "startRide: permission_needed (requesting always)")
            pendingConfig = configJson
            manager.requestAlwaysAuthorization()
            return "permission_needed"
        case .authorizedAlways:
            break
        default:
            // denied / restricted / when-in-use: the page shows the
            // "Allow all the time" toast, same as Android.
            nativeLog("SYS", "startRide: permission_needed (denied/restricted)")
            return "permission_needed"
        }
        // Scheduled currency gate: a stale schedule event (outside
        // [on-5, off] for its tab, Toronto minutes) starts nothing.
        if scheduled {
            let window = ScheduleManager.shared.latestWindow(forTab: cfg.tab)
            let nowMin = torontoMinutes(Date())
            if nowMin < window.on - 5 || nowMin > window.off {
                nativeLog("SCHED", "stale event ignored page=\(cfg.tab)")
                pushSyncIfActive()
                return "started"
            }
        }
        reconcile()
        var override = false
        // v88: a schedule override's trip record is written AFTER the
        // fresh ride is stamped (the stamp clears the card store, so
        // the overridden ride's frozen payload is stored after the
        // clear — the Android ordering).
        var overrideSubject: RideState? = nil
        if let live = ride, !live.completed, !live.ended {
            if !scheduled {
                // Manual start over a live ride: change NOTHING, resume it.
                nativeLog("START", "live ride exists — resuming ride=\(id8(live)) (check-first)")
                beginTracking()
                pushSync(toast: nil)
                return "started"
            }
            if live.tab == cfg.tab {
                // Scheduled start for the live ride's tab: resync, except a
                // never-fixed, zero-progress, non-schedule ride is re-tagged
                // as schedule-started.
                if live.lastFixTime == nil, live.stops.allSatisfy({ !$0.reached && !$0.skipped }),
                   live.startSource != "schedule" {
                    live.startSource = "schedule"
                    live.startTrigger = "open"
                    live.scheduledRide = true
                    persist()
                    nativeLog("SCHED", "re-tagged startSource=schedule ride=\(id8(live))")
                }
                pushSync(toast: nil)
                return "started"
            }
            // Scheduled start for a DIFFERENT tab: end the live ride into
            // the EndedStore, tear it down, then fall through to a fresh
            // create that must NOT clear that ended record.
            let old = live
            overrideSubject = old // v88: trip record written post-stamp
            if old.scheduledRide { markSchedConsumed(page: old.tab) }
            old.ended = true
            old.endedAt = Int(Date().timeIntervalSince1970 * 1000)
            old.endReason = "schedule-override"
            old.revision += 1
            EndedStore.save(old)
            LiveActivityManager.shared.end(rideId: old.rideId)
            nativeLog("SNAP", snapLogLine(ride: old, state: "ended"))
            nativeLog("SCHED", "schedule override: ended ride=\(id8(old)) route=\(old.tab) reason=schedule-override")
            teardownInMemory(old)
            RideStore.clear()
            jsEval?("if (typeof nativeNoRide === 'function') { try { nativeNoRide(); } catch(e){} }")
            override = true
        }
        // Fresh create: state from cfg, ALL stop flags zeroed explicitly,
        // identity zeroed (in applyConfig) then stamped fresh.
        applyConfig(jsonString: configJson, keepProgress: false)
        guard let r = ride else { return "error" }
        for s in r.stops {
            s.reached = false
            s.skipped = false
        }
        // Phase 4 ENABLE: a fresh ride starts with recovery credit available.
        r.recoveryCreditAvailable = true
        // v88 fresh-start resets (P10): a fresh ride's trip state is
        // zeroed here as well as in applyConfig, and the previous
        // ride's card ends now (D8).
        // v89 (P1): the clear below is tier-aware — a Tier A
        // (real-ride) card survives the stamp so a stub ride
        // starting now cannot erase it before its store is judged;
        // the snapshot attach gating (!active) keeps the retained
        // card off screen for the whole ride.
        r.tripTotalM = 0
        r.tripAnchorLat = 0
        r.tripAnchorLng = 0
        r.tripHasAnchor = false
        r.tripHasFix = false
        r.tripOnBusTaken = false
        r.tripOffsetM = 0
        r.tripSumStartTs = 0
        r.tripDelaySec = 0
        r.tripHasDelay = false
        r.tripWritten = false
        r.tripPersistMarkM = 0
        r.tripFieldsPresent = true
        TripSummaryStore.clearForRideStart()
        r.rideId = UUID().uuidString
        r.startedAt = Int(Date().timeIntervalSince1970 * 1000)
        r.startSource = scheduled ? "schedule" : "manual"
        // v55: the SLC evaluator's one-shot flag stamps its ride;
        // every other fresh start consumes (clears) it unstamped.
        r.slcStarted = pendingSlcStart
        pendingSlcStart = false
        // v87: stamp the trigger that produced this ride (A2).
        r.startTrigger = pendingStartTrigger.isEmpty ? (scheduled ? "open" : "manual") : pendingStartTrigger
        pendingStartTrigger = ""
        r.routeFingerprint = r.computeFingerprint()
        r.scheduledRide = scheduled
        if !override { EndedStore.clear() }
        persist()
        // v88: the overridden ride's record + card land after the
        // stamp (and its card clear) above.
        if let old = overrideSubject {
            writeTripRecord(ride: old, endReason: "schedule-override")
        }
        beginTracking()
        LiveActivityManager.shared.start(ride: r)
        nativeLog("SYS", "startRide: started stops=\(ride?.stops.count ?? 0)")
        return "started"
    }

    /// Schedule-notification tap entry (called by ViewController's thin
    /// wrapper): currency gate first, then a scheduled check-first start;
    /// on success the page is told the ride auto-started and resynced.
    func handleScheduleTap(tab: String) -> Bool {
        reconcile()
        let window = ScheduleManager.shared.latestWindow(forTab: tab)
        let nowMin = torontoMinutes(Date())
        if nowMin < window.on - 5 || nowMin > window.off {
            nativeLog("SCHED", "stale event ignored page=\(tab)")
            pushSyncIfActive()
            return true
        }
        guard let cfg = ScheduleManager.shared.configJSON(forTab: tab),
              startRide(configJson: cfg, scheduled: true) == "started" else {
            return false
        }
        if let r = ride, r.scheduledRide, r.tab == tab {
            markSchedConsumed(page: tab)
        }
        jsEval?("if (typeof nativeAutoStarted === 'function') { try { nativeAutoStarted(); } catch(e){} }")
        pushSync(toast: nil)
        return true
    }

    // MARK: - Scheduled start on activation (v44)
    //
    // The banner tap is no longer the only scheduled-start trigger: an app
    // open / foreground also checks whether a scheduled occurrence is
    // current, and if so runs the SAME handleScheduleTap path (currency
    // gate, reconcile, completed-hold, check-first all inherited). The
    // consumption marker is the one new guard: per tab it records
    // "yyyy-MM-dd|on" (Toronto date + the occurrence's on-minutes) once
    // that occurrence has produced its ride, so a ride that was stopped
    // or completed inside its window is never resurrected by a later
    // open. The marker is written when a scheduled start creates or
    // re-tags a ride, when a schedule ride is stopped or completed, and
    // when one is ended by a schedule override. It is read ONLY here -
    // the tap path never reads it, so taps behave exactly as before.

    private func schedOccurrence(page: String) -> String {
        return torontoDayKey(Date()) + "|" + String(ScheduleManager.shared.latestWindow(forTab: page).on)
    }

    private func markSchedConsumed(page: String) {
        UserDefaults.standard.set(schedOccurrence(page: page), forKey: "stcecilia_sched_consumed_" + page)
    }

    private func schedConsumed(page: String) -> Bool {
        return UserDefaults.standard.string(forKey: "stcecilia_sched_consumed_" + page) == schedOccurrence(page: page)
    }

    /// Activation trigger: called on cold launch (after restore(), before
    /// the page loads) and on every foreground. Fires handleScheduleTap
    /// for a tab only when ALL hold: schedule enabled, weekday rule
    /// satisfied, now inside [on-5, off], occurrence not consumed, and
    /// no live ride on the OTHER tab (skip - a mere open must not
    /// override a live ride; the banner tap keeps that power).
    /// v46: end a live schedule-started ride whose window off-time has
    /// passed. iOS schedules only start notifications, so without this
    /// a schedule-started ride that never completes tracks past its off
    /// until it finishes or is stopped by hand (found in v9.21
    /// acceptance). Evaluated in the scheduler's own space — Toronto
    /// day key + minutes — never as an absolute instant, so DST
    /// transition days stay exact.
    ///
    /// Guards: a live ride only; scheduledRide only (set solely by the
    /// schedule start paths, so manual rides are immune); not completed
    /// or ended (finishRide keeps its record — a completed ride opened
    /// later the same day must stay untouched); degenerate carried
    /// windows (off <= on or unset) never fire. On firing: log, post
    /// the end notification, then stopRide() itself (which writes the
    /// consumption marker and ends the Live Activity immediately).
    /// Returns true when it ended the ride.
    @discardableResult
    private func checkScheduleOff() -> Bool {
        guard let r = ride, r.scheduledRide, !r.completed, !r.ended else { return false }
        let on = r.tab == "am" ? r.schedOn1 : r.schedOn2
        let off = r.tab == "am" ? r.schedOff1 : r.schedOff2
        guard off > 0, off > on else { return false }
        let now = Date()
        let startDay = torontoDayKey(Date(timeIntervalSince1970: Double(r.startedAt) / 1000))
        let today = torontoDayKey(now)
        guard today >= startDay else { return false }
        let nowMin = torontoMinutes(now)
        guard today > startDay || nowMin > off else { return false }
        // v88: the schedule-off trip record, before stopRide()'s
        // clears (its own "manual" write then no-ops on the flag).
        writeTripRecord(ride: r, endReason: "schedule-off")
        nativeLog("SCHED", "off-stop ride=\(String(r.rideId.prefix(8))) tab=\(r.tab) off=\(off) now=\(nowMin)")
        postOffStopNotification()
        stopRide()
        return true
    }

    func checkScheduleOnActivation(source: String) {
        // v46: an already-live schedule ride past its off ends here
        // first — before the enabled/weekday gates, so the end depends
        // only on the ride itself, never on today's toggles.
        _ = checkScheduleOff()
        let d = UserDefaults.standard
        guard d.bool(forKey: "stcecilia_sched_enabled") else {
            nativeLog("SCHED", "activation (\(source)): skip - schedule disabled")
            return
        }
        let now = Date()
        if d.bool(forKey: "stcecilia_sched_weekdays") {
            let wd = torontoCalendar.component(.weekday, from: now)
            if wd == 1 || wd == 7 {
                nativeLog("SCHED", "activation (\(source)): skip - weekend, weekdays-only")
                return
            }
        }
        let nowMin = torontoMinutes(now)
        for tab in ["am", "pm"] {
            let window = ScheduleManager.shared.latestWindow(forTab: tab)
            if nowMin < window.on - 5 || nowMin > window.off {
                nativeLog("SCHED", "activation (\(source)): page=\(tab) outside window [\(window.on - 5),\(window.off)] now=\(nowMin)")
                continue
            }
            if schedConsumed(page: tab) {
                nativeLog("SCHED", "activation (\(source)): page=\(tab) skip - occurrence consumed")
                continue
            }
            if let r = ride, !r.ended, !r.completed, r.tab != tab {
                nativeLog("SCHED", "activation (\(source)): page=\(tab) skip - live ride on \(r.tab)")
                continue
            }
            if source == "launch", launchDeferred {
                // v55 amendment: a background-state launch (an SLC or
                // refresh relaunch of a terminated app) must not fire
                // and must not consume — from a background launch a
                // ride can start only via the SLC fence evaluator or
                // the first real foreground's own activation check.
                nativeLog("SCHED", "activation (launch): page=\(tab) would FIRE - deferred (background launch)")
                continue
            }
            nativeLog("SCHED", "activation (\(source)): page=\(tab) FIRE")
            _ = handleScheduleTap(tab: tab)
        }
    }

    /// v45 launch adoption: after restore(), adopt the live ride's Live
    /// Activity (start hook — keyed by rideId, so it adopts rather than
    /// duplicates). With no live ride, keep a still-lingering completed
    /// card (it carries its own 5-minute dismissal) and end the rest.
    func adoptLiveActivityOnLaunch() {
        if let r = ride, !r.completed, !r.ended {
            LiveActivityManager.shared.start(ride: r)
            return
        }
        var keepId: String? = nil
        if let stored = RideStore.load(), stored.completed, let at = stored.completedAt,
           Date().timeIntervalSince(at) < 300 {
            keepId = stored.rideId
        }
        LiveActivityManager.shared.sweep(currentRideId: keepId)
    }

    /// D7: skip the next unreached stop natively. Marks it reached+skipped
    /// with NO arrival side-effects (no ntfy, no sound); skipping the last
    /// unreached stop ends the ride as ENDED (reason "skip-final").
    func skipNext() {
        guard let r = ride else {
            nativeLog("SKIP", "no-op (no active ride)")
            return
        }
        // v61: there is no next stop in the walk-home phase.
        if r.walkPhase {
            nativeLog("SKIP", "no-op (walk-home phase)")
            return
        }
        guard let idx = r.stops.firstIndex(where: { !$0.reached && !$0.skipped }) else {
            nativeLog("SKIP", "no-op (no unreached stop)")
            return
        }
        r.stops[idx].reached = true
        r.stops[idx].skipped = true
        persist()
        nativeLog("SKIP", "skipped next stop \(r.stops[idx].label) ride=\(id8(r))")
        if firstUnreached(r) == -1 {
            // v88: the record is this ending's closing signal — frozen
            // (and the flag set) before the ended record is saved.
            writeTripRecord(ride: r, endReason: "skip-final")
            r.ended = true
            r.endedAt = Int(Date().timeIntervalSince1970 * 1000)
            r.endReason = "skip-final"
            r.revision += 1
            EndedStore.save(r)
            RideStore.clear()
            // End the Live Activity with the ride (immediate dismissal):
            // this path finalizes the ride itself, so nothing else ends it.
            LiveActivityManager.shared.end(rideId: r.rideId)
            markPositionInactive(ride: r)
            ride = nil
            nearCounts = []
            manager.stopUpdatingLocation()
            removeStartNote()
            nativeLog("SNAP", snapLogLine(ride: r, state: "ended"))
            jsEval?("if (typeof nativeNoRide === 'function') { try { nativeNoRide(); } catch(e){} }")
        } else {
            pushSync(toast: nil)
        }
    }

    func stopRide() {
        nativeLog("SYS", "stopRide")
        guard let ending = ride else { return }
        // v61 (SIMP-1b): a stop during the walk phase runs the deferred
        // got-off ending instead of the plain teardown. (The schedule
        // off-stop funnels through here too.)
        if ending.walkPhase {
            nativeLog("SYS", "stop during walk-home phase - running got-off ending")
            let devTag = ending.deviceId.isEmpty ? "" : " [" + ending.deviceId + "]" + (ending.deviceLabel.isEmpty ? "" : " (" + ending.deviceLabel + ")")
            runGotOffEnding(ride: ending, devTag: devTag)
            return
        }
        // v88 (B1): freeze the record + card BEFORE the clears below
        // (the skip-final precedent: finalize state before teardown).
        // The card store is deliberately not among the stores cleared.
        writeTripRecord(ride: ending, endReason: "manual")
        if ending.scheduledRide { markSchedConsumed(page: ending.tab) }
        LiveActivityManager.shared.end(rideId: ending.rideId)
        markPositionInactive(ride: ending)
        startNotificationPending = false
        startNotificationShownAccuracy = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.startNotificationID])
        ride = nil
        nearCounts = []
        manager.stopUpdatingLocation()
        RideStore.clear()
        EndedStore.clear()
        nativeLog("SNAP", snapLogLine(ride: nil, state: "none"))
        flushLogsIfDue(force: true)
        jsEval?("if (typeof nativeNoRide === 'function') { try { nativeNoRide(); } catch(e){} }")
    }

    func markReached() {
        guard let r = ride else { return }
        let idx = r.stops.firstIndex(where: { !$0.reached }) ?? -1
        if idx >= 0 && idx < r.stops.count {
            nativeLog("STOP", "markReached manual: \(r.stops[idx].label)")
            arrive(at: idx)
        }
    }

    func updateConfig(configJson: String?) {
        nativeLog("SYS", "updateConfig")
        guard let configJson = configJson,
              let data = configJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        let cfg = RideState(json: obj)
        // Settings acknowledgment runs BEFORE anything is applied.
        acknowledgeSettings(cfg)
        // Always refresh the schedule (must survive with no active ride).
        ScheduleManager.shared.apply(config: cfg)
        if let r = ride {
            // §5: during a ride ONLY settings fields are copied into the
            // live ride — never tab/page/stops/progress/identity/
            // scheduledRide — so a page reopen can never move the route.
            r.followerOn = cfg.followerOn
            r.sound = cfg.sound
            r.myStopAm = cfg.myStopAm
            r.myStopPm = cfg.myStopPm
            r.homeLat = cfg.homeLat
            r.homeLng = cfg.homeLng
            r.deviceId = cfg.deviceId
            r.deviceLabel = cfg.deviceLabel
            r.topic = cfg.topic
            r.fbBase = cfg.fbBase
            r.fbPath = cfg.fbPath
            r.snapDistance = cfg.snapDistance
            r.schedEnabled = cfg.schedEnabled
            r.schedOn1 = cfg.schedOn1
            r.schedOff1 = cfg.schedOff1
            r.schedOn2 = cfg.schedOn2
            r.schedOff2 = cfg.schedOff2
            r.schedWeekdaysOnly = cfg.schedWeekdaysOnly
            persist()
            nativeLog("CFG", "settings applied during ride (route unchanged)")
            pushSync(toast: nil)
        }
    }

    /// Status JSON for the WebView to resync; "" when no ride is active.
    /// A recently completed ride (within 15 min) is returned with
    /// active=false so the page can show the arrived UI after a background
    /// finish. Shape mirrors Android's getStatusJson().
    func statusJson() -> String {
        reconcile()
        if let r = ride, !r.stops.isEmpty {
            return statusPayload(ride: r, active: true)
        }
        if let r = RideStore.load(), !r.stops.isEmpty, r.completed {
            if let at = r.completedAt, Date().timeIntervalSince(at) < 60 {
                return statusPayload(ride: r, active: false)
            }
            // Expired (reconcile's housekeeping normally clears this first).
            RideStore.clear()
        }
        if let e = EndedStore.load(), !e.stops.isEmpty, e.ended {
            return statusPayload(ride: e, active: false)
        }
        return ""
    }

    private func statusPayload(ride r: RideState, active: Bool) -> String {
        var payload: [String: Any] = [
            "active": active,
            "completed": r.completed,
            "page": r.page,
            "tab": r.tab,
            "reached": r.stops.map { $0.reached },
            "skipped": r.stops.map { $0.skipped },
            "next": firstUnreached(r),
            "total": r.stops.count
        ]
        if r.ended {
            payload["ended"] = true
        }
        // on-bus pill for driver map: poll path must include it (like pushSync).
        if active, let obs = onBusStop {
            payload["onBus"] = obs
        }
        // Phase 1 (shadow mode): the unified snapshot rides alongside the
        // legacy fields. Nothing reads it yet; the GUI still uses the
        // legacy fields above.
        payload["snapshot"] = buildSnapshot(ride: r, active: active)
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let s = String(data: data, encoding: .utf8) else { return "" }
        return s
    }

    /// Phase 1 unified ride-state snapshot (schema 1), built fresh from
    /// the ride being served on every status call. Pure read: no state
    /// changes. Identity fields are null until stamped (legacy rides).
    private func buildSnapshot(ride r: RideState, active: Bool) -> [String: Any] {
        var rideIdVal: Any = NSNull()
        if !r.rideId.isEmpty { rideIdVal = r.rideId }
        var startedAtVal: Any = NSNull()
        if r.startedAt != 0 { startedAtVal = r.startedAt }
        var startSourceVal: Any = NSNull()
        if !r.startSource.isEmpty { startSourceVal = r.startSource }
        var fingerprintVal: Any = NSNull()
        if !r.routeFingerprint.isEmpty { fingerprintVal = r.routeFingerprint }
        var nextIndex = -1
        var nextLabelVal: Any = NSNull()
        for i in 0..<r.stops.count {
            if !r.stops[i].reached && !r.stops[i].skipped {
                nextIndex = i
                nextLabelVal = r.stops[i].label
                break
            }
        }
        var onBusVal: Any = NSNull()
        if active, let obs = onBusStop { onBusVal = obs }
        // lastFix only when the served ride is the live tracker ride.
        var lastFixVal: Any = NSNull()
        if active, self.ride === r, let t = r.lastFixTime {
            lastFixVal = ["at": Int(t.timeIntervalSince1970 * 1000),
                          "acc": r.lastFixAccuracy] as [String: Any]
        }
        var healthVal: Any = NSNull()
        if active {
            if let t = r.lastFixTime, Date().timeIntervalSince(t) <= 30 {
                healthVal = "live"
            } else {
                healthVal = "waiting"
            }
        }
        var snap: [String: Any] = [
            "schema": 1,
            "rideId": rideIdVal,
            "revision": r.revision,
            "state": r.ended ? "ended" : (active ? "active" : "completed"),
            "startedAt": startedAtVal,
            "startSource": startSourceVal,
            "route": [
                "page": r.page,
                "tab": r.tab,
                "fingerprint": fingerprintVal,
                "stops": r.stops.map { s in
                    ["label": s.label, "name": s.name, "lat": s.lat, "lng": s.lng,
                     "reached": s.reached, "skipped": s.skipped] as [String: Any]
                }
            ] as [String: Any],
            "progress": [
                "reached": r.stops.filter { $0.reached }.count,
                "skipped": r.stops.filter { $0.skipped }.count,
                "total": r.stops.count,
                "nextIndex": nextIndex,
                "nextLabel": nextLabelVal
            ] as [String: Any],
            "onBus": onBusVal,
            "lastFix": lastFixVal,
            "schedule": [
                "enabled": r.schedEnabled,
                "on1": r.schedOn1,
                "off1": r.schedOff1,
                "on2": r.schedOn2,
                "off2": r.schedOff2,
                "weekdaysOnly": r.schedWeekdaysOnly
            ] as [String: Any],
            "settings": [
                "followerOn": r.followerOn,
                "sound": r.sound,
                "myStopAm": r.myStopAm,
                "myStopPm": r.myStopPm,
                "deviceId": r.deviceId,
                "settingsRev": UserDefaults.standard.integer(forKey: Self.settingsRevKey),
                "settingsAcked": UserDefaults.standard.bool(forKey: Self.settingsAckedKey)
            ] as [String: Any],
            "updatedAt": Int(Date().timeIntervalSince1970 * 1000),
            "health": healthVal
        ]
        if r.ended {
            snap["endedAt"] = r.endedAt
            snap["endReason"] = r.endReason
        }
        // v88: the frozen trip record rides the snapshot — the driver
        // page renders its Trip Summary card from this exact payload
        // (the same object the followers render from trips/).
        // v89 (P1): attach when no ride is active, or when the
        // stored payload is this ride's own (endTs at/after its
        // stamp). A Tier A card now survives ride starts
        // (tier-aware clear), and without this gate it would render
        // throughout the next live ride. The own-ride arm is the
        // walk-home got-off reveal (D9): walk-phase snapshots are
        // active=true, and the card frozen at the got-off must ride
        // them so the phone reveals simultaneously with the
        // follower. A retained previous-ride card (endTs before
        // this ride's stamp) stays gated; the page applies the
        // same discriminator when rendering.
        if let rec = TripSummaryStore.load() {
            let endTs = (rec["endTs"] as? NSNumber)?.intValue ?? 0
            if !active || (r.startedAt != 0 && endTs >= r.startedAt) {
                snap["tripSummary"] = rec
            }
        }
        return snap
    }

    /// Phase 1 SNAP log line (shadow mode). Format:
    /// rev=<n> state=<active|completed|none> route=<page|-> fp=<fp8|->
    /// ride=<id8|-> startedAt=<ms|-> src=<source|-> reached=<n>/<total>
    /// next=<label|->
    private func snapLogLine(ride r: RideState?, state: String) -> String {
        guard let r = r else {
            return "rev=0 state=none route=- fp=- ride=- startedAt=- src=- reached=0/0 next=-"
        }
        let reachedCount = r.stops.filter { $0.reached }.count
        var nextLabel = "-"
        for s in r.stops where !s.reached && !s.skipped {
            nextLabel = s.label
            break
        }
        let route = r.page.isEmpty ? "-" : r.page
        let fp = r.routeFingerprint.isEmpty ? "-" : String(r.routeFingerprint.prefix(8))
        let rid = r.rideId.isEmpty ? "-" : String(r.rideId.prefix(8))
        let started = r.startedAt == 0 ? "-" : "\(r.startedAt)"
        let src = r.startSource.isEmpty ? "-" : r.startSource
        return "rev=\(r.revision) state=\(state) route=\(route) fp=\(fp) ride=\(rid) startedAt=\(started) src=\(src) reached=\(reachedCount)/\(r.stops.count) next=\(nextLabel)"
    }

    // MARK: - Phase 4 recovery evaluation (ENABLED)

    /// First stop at or after `idx` that is neither reached nor skipped,
    /// or -1 when there is none.
    private func recoveryUnreachedIndex(_ r: RideState, from idx: Int) -> Int {
        var i = idx
        while i < r.stops.count {
            if !r.stops[i].reached && !r.stops[i].skipped { return i }
            i += 1
        }
        return -1
    }

    /// Arm the one-shot recovery evaluation for a ride restored in
    /// restore(). Judge order at restore: (a) established-position
    /// guard — if NO stop is already passed (reached or skipped) the
    /// verdict is logged immediately here (no-established-position)
    /// and nothing arms; (b) else the final-stop case (next stop N
    /// has no following unreached stop) logs immediately here and
    /// never arms; otherwise the evaluation arms for the first
    /// fresh fix.
    private func armRecoveryEvaluation(for r: RideState) {
        // v61: a walk-phase ride never arms stop recovery (SIMP-7).
        guard !r.completed, !r.ended, !r.walkPhase else { return }
        let nextIdx = recoveryUnreachedIndex(r, from: 0)
        guard nextIdx >= 0 else { return }
        let followingIdx = recoveryUnreachedIndex(r, from: nextIdx + 1)
        // (a) Established-position guard: at least one stop must
        // already be passed at restore.
        let hasPassed = r.stops.contains { $0.reached || $0.skipped }
        guard hasPassed else {
            let followingLabel = followingIdx >= 0 ? r.stops[followingIdx].label : "-"
            nativeLog("RECOVERY", "verdict=would-not ride=\(id8(r)) route=\(r.tab) next=\(r.stops[nextIdx].label) following=\(followingLabel) distNext=-1 distFollowing=-1 acc=-1 reason=no-established-position fixSource=none")
            return
        }
        // (b) Final-stop case.
        guard followingIdx >= 0 else {
            nativeLog("RECOVERY", "verdict=would-not ride=\(id8(r)) route=\(r.tab) next=\(r.stops[nextIdx].label) following=- distNext=-1 distFollowing=-1 acc=-1 reason=final-stop fixSource=none")
            return
        }
        recoveryArmed = true
        recoveryRideId = r.rideId
        recoveryNextIdx = nextIdx
        recoveryFollowingIdx = followingIdx
    }

    /// Evaluate the armed recovery check once, on the first FRESH
    /// fix the resumed tracker processes. Called only from
    /// didUpdateLocations, before the invalid-accuracy guard, so a
    /// poor/invalid first fresh fix still logs (poor-accuracy).
    /// Freshness: a fix whose own CLLocation.timestamp is more than
    /// 30s old is IGNORED — the evaluation stays armed and waits for
    /// the first fresh fix. Disarms before logging/applying so it
    /// can fire exactly once. On progression with credit available
    /// it APPLIES one silent skip of stop N (verdict=advanced) and
    /// returns; didUpdateLocations then continues processing this
    /// same fix through handleLocation against the NEW next stop.
    private func evaluateRecoveryIfArmed(loc: CLLocation, ride r: RideState) {
        guard recoveryArmed else { return }
        // Fix freshness (<=30s old): stale cached fixes are ignored
        // and the evaluation stays armed — checked BEFORE disarming.
        guard Date().timeIntervalSince(loc.timestamp) <= 30 else { return }
        let armedRideId = recoveryRideId
        let nextIdx = recoveryNextIdx
        let followingIdx = recoveryFollowingIdx
        recoveryArmed = false
        recoveryRideId = ""
        recoveryNextIdx = -1
        recoveryFollowingIdx = -1
        // Only the restored ride itself qualifies — a different ride
        // started later in the same process never inherits the arm.
        guard r.rideId == armedRideId else { return }
        guard nextIdx >= 0, followingIdx >= 0,
              nextIdx < r.stops.count, followingIdx < r.stops.count else { return }
        let nextStop = r.stops[nextIdx]
        let followingStop = r.stops[followingIdx]
        let distNext = Int(loc.distance(from: CLLocation(latitude: nextStop.lat, longitude: nextStop.lng)))
        let distFollowing = Int(loc.distance(from: CLLocation(latitude: followingStop.lat, longitude: followingStop.lng)))
        let acc = Int(loc.horizontalAccuracy)
        var verdict: String
        var reason: String
        if loc.horizontalAccuracy < 0 || acc > 100 {
            verdict = "would-not"
            reason = "poor-accuracy"
        } else if distNext - distFollowing >= 20 {
            if !r.recoveryCreditAvailable {
                // Progression judged but the one credit is spent:
                // log would-advance/credit-spent, apply NOTHING
                // (the one-shot is still consumed — disarmed above).
                verdict = "would-advance"
                reason = "credit-spent"
            } else if recoveryUnreachedIndex(r, from: 0) != nextIdx
                        || r.stops[followingIdx].reached || r.stops[followingIdx].skipped {
                // Safety re-check at apply time: N must still be the
                // first unpassed stop and the captured following stop
                // must still be unpassed. If not, do NOT apply (this
                // is a deviation from the armed state) — log the
                // unapplied progression verdict.
                verdict = "would-advance"
                reason = "progression"
            } else {
                // APPLY the one-stop advance. The marking is exactly
                // skipNext()'s core marking (LocationTracker.skipNext:
                // reached=true + skipped=true, then persist) inlined —
                // skipNext() itself is NOT called, so its skip-final
                // ENDED branch can never fire here; it also cannot
                // apply on the merits, because the captured following
                // stop was just re-verified unpassed, so a stop still
                // remains after N. Passed-but-silent: arrive() is not
                // called, so there is NO arrival popup/notification,
                // NO arrival ntfy, NO My Stop waiting/got-off event
                // and NO on-bus synthesis for N — only the two flag
                // assignments below, the credit spend, and persist()
                // (revision bump + RideStore save + SNAP line), plus
                // a silent pushSync (toast=nil) like skipNext's
                // non-final branch so the page mirrors the snapshot.
                r.stops[nextIdx].reached = true
                r.stops[nextIdx].skipped = true
                // Spend the ride's one recovery credit (persisted
                // with the ride state by the persist() below).
                r.recoveryCreditAvailable = false
                persist()
                pushSync(toast: nil)
                verdict = "advanced"
                reason = "progression"
            }
        } else {
            verdict = "would-not"
            reason = "no-progression"
        }
        nativeLog("RECOVERY", "verdict=\(verdict) ride=\(id8(r)) route=\(r.tab) next=\(nextStop.label) following=\(followingStop.label) distNext=\(distNext) distFollowing=\(distFollowing) acc=\(acc) reason=\(reason) fixSource=first-fix")
    }

    /// Resume a persisted ride on launch (mirrors Android's START_STICKY restart).
    /// A completed ride is for display only — never resume it as an active ride.
    func restore() {
        // Phase 2: reconcile the stored state before anything resumes it —
        // a stale / legacy / interrupted-ending ride never comes back live.
        reconcile()
        // v89 (P3): a trip record whose PUT never landed gets its
        // retry at launch, ride or no ride.
        retryPendingTripRecord()
        guard let r = RideStore.load(), !r.stops.isEmpty, !r.completed else { return }
        ride = r
        // Phase 4 ENABLE: arm the one-shot recovery evaluation
        // exactly here — restore() is launch-only, so this arm is
        // inherently process-death-only. Never arm anywhere else.
        armRecoveryEvaluation(for: r)
        // No stamping here: identity loads with the state (a legacy state
        // has none and keeps none).
        nativeLog("SNAP", snapLogLine(ride: r, state: "active"))
        beginTracking()
    }

    // MARK: - Internals

    private func applyConfig(jsonString: String, keepProgress: Bool) {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        let cfg = RideState(json: obj)
        if keepProgress, let r = ride, r.stops.count == cfg.stops.count {
            for i in 0..<cfg.stops.count {
                cfg.stops[i].reached = r.stops[i].reached
                cfg.stops[i].skipped = r.stops[i].skipped
            }
            cfg.scheduledRide = r.scheduledRide
            // Same ride continuing (Phase 1): identity carries over too.
            cfg.rideId = r.rideId
            cfg.startedAt = r.startedAt
            cfg.startSource = r.startSource
            cfg.slcStarted = r.slcStarted
            cfg.routeFingerprint = r.routeFingerprint
            cfg.revision = r.revision
            // Same ride continuing: its recovery credit carries over.
            cfg.recoveryCreditAvailable = r.recoveryCreditAvailable
            // v88 (P10): the trip state carries over too — every trip
            // field is in all three applyConfig lists.
            cfg.tripTotalM = r.tripTotalM
            cfg.tripAnchorLat = r.tripAnchorLat
            cfg.tripAnchorLng = r.tripAnchorLng
            cfg.tripHasAnchor = r.tripHasAnchor
            cfg.tripHasFix = r.tripHasFix
            cfg.tripOnBusTaken = r.tripOnBusTaken
            cfg.tripOffsetM = r.tripOffsetM
            cfg.tripSumStartTs = r.tripSumStartTs
            cfg.tripDelaySec = r.tripDelaySec
            cfg.tripHasDelay = r.tripHasDelay
            cfg.tripWritten = r.tripWritten
            cfg.tripPersistMarkM = r.tripPersistMarkM
            cfg.tripFieldsPresent = r.tripFieldsPresent
        } else {
            // No merge: identity must not leak in from the incoming JSON
            // (a stored schedule config is serialized via toJSON and can
            // carry a previous ride's identity). startRide stamps a fresh
            // identity when it finds rideId empty; restore() never comes
            // through here.
            cfg.rideId = ""
            cfg.startedAt = 0
            cfg.startSource = ""
            cfg.slcStarted = false
            cfg.routeFingerprint = ""
            cfg.revision = 0
            // No merge: recovery credit must not leak in from the
            // incoming JSON either — a fresh ride has credit available.
            cfg.recoveryCreditAvailable = true
            // v88 (P10): no merge — the trip state must not leak in
            // from the incoming JSON either (a stored schedule config
            // is serialized via toJSON and can carry a previous
            // ride's trip fields). Zeroed; v88 manages them from here.
            cfg.tripTotalM = 0
            cfg.tripAnchorLat = 0
            cfg.tripAnchorLng = 0
            cfg.tripHasAnchor = false
            cfg.tripHasFix = false
            cfg.tripOnBusTaken = false
            cfg.tripOffsetM = 0
            cfg.tripSumStartTs = 0
            cfg.tripDelaySec = 0
            cfg.tripHasDelay = false
            cfg.tripWritten = false
            cfg.tripPersistMarkM = 0
            cfg.tripFieldsPresent = true
        }
        ride = cfg
        ScheduleManager.shared.apply(config: cfg)
        persist()
    }

    private func beginTracking() {
        guard ride != nil else { return }
        nearCounts = []
        checkpointProgress.removeAll()
        lastCpLogAt = .distantPast
        onBusStop = nil
        startNotificationPending = true
        startNotificationShownAccuracy = nil
        persist()
        manager.startUpdatingLocation()
    }

    private func persist() {
        if let r = ride {
            r.revision += 1
            RideStore.save(r)
            nativeLog("SNAP", snapLogLine(ride: r, state: r.completed ? "completed" : "active"))
            LiveActivityManager.shared.sync(ride: r)
        }
    }

    private func firstUnreached(_ r: RideState) -> Int {
        for i in 0..<r.stops.count {
            if !r.stops[i].reached { return i }
        }
        return -1
    }

    private func finishRide() {
        // v61 (SIMP-1b): an ending during the walk phase runs the
        // deferred got-off ending instead of completing the route.
        if let r = ride, r.walkPhase {
            nativeLog("SYS", "finishRide during walk-home phase - running got-off ending")
            let devTag = r.deviceId.isEmpty ? "" : " [" + r.deviceId + "]" + (r.deviceLabel.isEmpty ? "" : " (" + r.deviceLabel + ")")
            runGotOffEnding(ride: r, devTag: devTag)
            return
        }
        nativeLog("SYS", "finishRide")
        startNotificationPending = false
        startNotificationShownAccuracy = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.startNotificationID])
        // Keep the state marked completed (with a timestamp) instead of
        // deleting it, so the WebView can show the arrived UI on resume.
        if let r = ride {
            // v88 (B1): freeze the record + card first — the card
            // serves from TripSummaryStore, not from this completed
            // state (which expires after 60 s).
            writeTripRecord(ride: r, endReason: "route-complete")
            r.completed = true
            r.completedAt = Date()
            r.revision += 1
            RideStore.save(r)
            if r.scheduledRide { markSchedConsumed(page: r.tab) }
            LiveActivityManager.shared.endCompleted(ride: r)
            markPositionInactive(ride: r)
            nativeLog("SNAP", snapLogLine(ride: r, state: "completed"))
        }
        ride = nil
        nearCounts = []
        manager.stopUpdatingLocation()
        flushLogsIfDue(force: true)
        jsEval?("if (typeof nativeFinished === 'function') { try { nativeFinished(); } catch(e){} }")
    }

    // MARK: - Arrival detection (port of TrackingService.handleLocation)

    private func handleLocation(_ loc: CLLocation, accuracy: Double, ride r: RideState) {
        let lat = loc.coordinate.latitude
        let lng = loc.coordinate.longitude
        r.lastFixTime = Date()
        r.lastFixAccuracy = accuracy
        jsEval?("if (typeof nativePosition === 'function') { try { nativePosition(\(lat),\(lng),\(Int(accuracy))); } catch(e){} }")

        // Throttled GPS log for the Logs panel (1/sec max).
        let now = Date()
        if now.timeIntervalSince(lastGpsLogAt) >= 1.0 {
            lastGpsLogAt = now
            nativeLog("GPS", String(format: "fix lat=%.6f lng=%.6f acc=%dm", lat, lng, Int(accuracy)))
        }

        // v61: in the walk-home phase, fixes test ONLY the home point —
        // no snap, no stop arrivals, no look-ahead. v63: each fix also
        // feeds the position writer (after the home test, and not on
        // the arrival fix itself) so the walk publishes like a ride.
        if r.walkPhase {
            evaluateHomeArrival(loc: loc, accuracy: accuracy, ride: r)
            if !homeArrived {
                posPendingSpeedMs = loc.speed
                maybeSendPosition(lat: lat, lng: lng, accuracy: accuracy, ride: r)
            }
            return
        }

        // v88 Trip Summary: accumulate from every non-walk ride fix
        // (P2 — the hook sits below the walk-phase return on purpose).
        tripAccumulate(ride: r, lat: lat, lng: lng, accuracy: accuracy)

        var idx = firstUnreached(r)
        var snappedThisFix = false
        // Snap-forward ONLY at ride start (no stops reached yet).
        // Mid-ride stays strictly sequential — never reintroduce mid-ride snap.
        if idx != -1 && idx == 0 && accuracy <= 150 {
            var best = -1
            var bestDist = Double.greatestFiniteMagnitude
            for i in idx..<r.stops.count {
                if r.stops[i].reached { continue }
                let d = haversine(lat1: lat, lon1: lng,
                                  lat2: r.stops[i].lat, lon2: r.stops[i].lng)
                if d < bestDist { bestDist = d; best = i }
            }
            // Safeguard: never snap more than 3 stops ahead on startup,
            // UNLESS high-accuracy (<=30m). Precise fix near far stop = real
            // mid-route boarding; coarse fix jumping far = cold-GPS glitch.
            let maxSkip = 3
            let highAccuracy = accuracy <= 30
            if !highAccuracy && best > idx && (best - idx) > maxSkip {
                best = -1
            }
            if best > idx && bestDist <= r.snapDistance {
                snappedThisFix = true
                nativeLog("STOP", "Snap forward \(idx)->\(best) (\(r.stops[best].label)) dist=\(Int(bestDist))m")
                sendStartingNotice(best: best, ride: r)
                for i in idx..<best {
                    r.stops[i].reached = true
                    r.stops[i].skipped = true
                }
                idx = best
                persist()
                pushSync(toast: "Starting from \(r.stops[best].label) — earlier stops skipped.")
            }
        }
        guard idx != -1 else { finishRide(); return }

        if testArrivalTier(at: idx, lat: lat, lng: lng, accuracy: accuracy, ride: r) != nil {
            arrive(at: idx, genuineGps: true)
        } else if !snappedThisFix && !recoveryJudgedThisFix {
            // v48: live one-stop look-ahead (see maybeLookAhead).
            maybeLookAhead(idx: idx, lat: lat, lng: lng, accuracy: accuracy, ride: r)
        }

        // Ride-start confirmation: once per ride, on the first fix, after
        // snap/arrival processing so the counts reflect this fix.
        if startNotificationPending {
            startNotificationPending = false
            if ride != nil { postStartNotification(accuracy: accuracy, ride: r) }
        } else if ride != nil, let shown = startNotificationShownAccuracy,
                  Int(accuracy.rounded()) < shown {
            // Accuracy beat what the start note shows: quietly re-post
            // (same identifier) so the note tracks the best fix, like
            // Android's live banner. No threshold \u2014 any improvement.
            postStartNotification(accuracy: accuracy, ride: r)
        }

        // On-bus detection (AM only)
        checkOnBusCheckpoints(lat: lat, lng: lng, accuracy: accuracy, ride: r)

        // Live Tracker (v50): the position write goes last — after all
        // arrival processing — and never blocks it.
        posPendingSpeedMs = loc.speed
        maybeSendPosition(lat: lat, lng: lng, accuracy: accuracy, ride: r)
    }

    private func ensureNearCounts(ride r: RideState) {
        if nearCounts.count != r.stops.count { nearCounts = [Int](repeating: 0, count: r.stops.count) }
    }

    /// Runs one stop's arrival tiers against a fix, using that stop's
    /// own radius/accuracy limit and its own Tier-2 counter (updated
    /// independently of any other stop tested on the same fix — R4).
    /// Returns (tier, distanceMetres) when the stop fires, else nil.
    private func testArrivalTier(at sIdx: Int, lat: Double, lng: Double, accuracy: Double, ride r: RideState) -> (tier: String, dist: Double)? {
        let s = r.stops[sIdx]
        ensureNearCounts(ride: r)
        var counter = nearCounts[sIdx]
        let res = testArrivalTierCore(tLat: s.lat, tLng: s.lng, radius: s.radius, limit: s.acc ?? 50,
                                      counter: &counter, lat: lat, lng: lng, accuracy: accuracy)
        nearCounts[sIdx] = counter
        return res
    }

    /// v61 (SIMP-3): the tier core, parameterized so the My Home Stop
    /// point is judged by exactly the same code as the stops. The
    /// Tier-2 counter arrives by reference (a stop's nearCounts slot,
    /// or the tracker's home counter).
    private func testArrivalTierCore(tLat: Double, tLng: Double, radius: Double, limit: Double,
                                     counter: inout Int, lat: Double, lng: Double,
                                     accuracy: Double) -> (tier: String, dist: Double)? {
        let distance = haversine(lat1: lat, lon1: lng, lat2: tLat, lon2: tLng)
        if distance <= radius && accuracy <= limit {
            // Tier 1: confident fix — arrive immediately.
            return ("tier1", distance)
        }
        if distance <= 15 && accuracy <= 150 {
            // Very close to the pin — trust it even with moderate accuracy.
            return ("very-close", distance)
        }
        if accuracy <= 200 && distance <= radius + accuracy {
            // Tier 2: poor accuracy (phone pocketed) — 3 consecutive
            // fixes near the stop confirm the arrival.
            counter += 1
            if counter >= 3 {
                counter = 0
                return ("tier2", distance)
            }
        } else {
            counter = 0
        }
        return nil
    }

    /// "Stop A (9): ..." -> "Stop A"; "Stop 5: ..." -> "Stop 5".
    private func shortStopName(_ label: String) -> String {
        var h = label
        if let c = h.firstIndex(of: ":") { h = String(h[..<c]).trimmingCharacters(in: .whitespaces) }
        if let p = h.firstIndex(of: "(") { h = String(h[..<p]).trimmingCharacters(in: .whitespaces) }
        return h
    }

    /// v48 live one-stop look-ahead: the current stop did not fire on
    /// this fix, so test ONLY the following stop with its own normal
    /// tiers. If it fires, the current stop is marked reached+skipped
    /// with the D7 mechanics (no arrival side effects for it —
    /// Decision 3: even if it is My Stop), the frozen [SKIP] line is
    /// logged, the ⏭ notice is sent BEFORE the arrival send, and the
    /// arrival processes normally. Armed only once position is
    /// established (Decision 6); the final stop can never be skipped;
    /// at most one advance per fix (Q8).
    private func maybeLookAhead(idx: Int, lat: Double, lng: Double, accuracy: Double, ride r: RideState) {
        if idx < 1 { return }
        let nIdx = idx + 1
        if nIdx >= r.stops.count { return }
        guard let res = testArrivalTier(at: nIdx, lat: lat, lng: lng, accuracy: accuracy, ride: r) else { return }
        let cur = r.stops[idx]
        let nxt = r.stops[nIdx]
        cur.reached = true
        cur.skipped = true
        ensureNearCounts(ride: r)
        nearCounts[nIdx] = 0
        nativeLog("SKIP", "look-ahead: \(shortStopName(cur.label)) skipped (\(shortStopName(nxt.label)) arrival, \(res.tier), \(Int(res.dist.rounded()))m) ride=\(String(r.rideId.prefix(8)))")
        sendSkippedNotice(cur: cur, ride: r)
        arrive(at: nIdx, genuineGps: true)
    }

    /// The ⏭ skipped notice, mirroring the arrival send's gating and
    /// [NTFY] verdict logging. Issued before the arrival's own send.
    // v54: ride-start snap notice - sent when the snap below skips
    // >=1 stop, so followers can move their next-stop glow before
    // the first real event (display-only hint on the follower).
    private func sendStartingNotice(best: Int, ride r: RideState) {
        let devTag = r.deviceId.isEmpty ? "" : " [" + r.deviceId + "]" + (r.deviceLabel.isEmpty ? "" : " (" + r.deviceLabel + ")")
        let msg = "📱\(devTag) starting at \(r.stops[best].label)."
        if r.followerOn && !r.topic.isEmpty {
            nativeLog("NTFY", "Sending starting: \(msg)")
            NtfyClient.post(topic: r.topic, message: msg) { [weak self] in
                DispatchQueue.main.async { self?.nativeLog("NTFY", "Sent: \(msg)") }
            }
        } else {
            nativeLog("NTFY", "Suppressed starting (follower alerts off): \(msg)")
        }
    }


    private func sendSkippedNotice(cur: RideStop, ride r: RideState) {
        let devTag = r.deviceId.isEmpty ? "" : " [" + r.deviceId + "]" + (r.deviceLabel.isEmpty ? "" : " (" + r.deviceLabel + ")")
        let msg = "⏭\(devTag) skipped \(cur.label)."
        if r.followerOn && !r.topic.isEmpty {
            nativeLog("NTFY", "Sending skipped: \(msg)")
            NtfyClient.post(topic: r.topic, message: msg) { [weak self] in
                DispatchQueue.main.async { self?.nativeLog("NTFY", "Sent: \(msg)") }
            }
        } else {
            nativeLog("NTFY", "Suppressed skipped (follower alerts off): \(msg)")
        }
    }

    private func checkOnBusCheckpoints(lat: Double, lng: Double, accuracy: Double, ride r: RideState) {
        guard r.page == "am" else { return }
        guard !Self.amCheckpoints.isEmpty else {
            nativeLog("BUS-DETECT", "No checkpoints loaded!")
            return
        }
        let now = Date()
        let shouldLog = now.timeIntervalSince(lastCpLogAt) >= 10.0
        for (stopIdx, seq, cpLat, cpLng) in Self.amCheckpoints {
            guard stopIdx < r.stops.count else { continue }
            let stop = r.stops[stopIdx]
            guard stop.reached else { continue }
            let prog = checkpointProgress[stopIdx] ?? 0
            guard prog == seq else { continue }
            let d = haversine(lat1: lat, lon1: lng, lat2: cpLat, lon2: cpLng)
            if shouldLog {
                nativeLog("BUS-DETECT", "Stop \(stop.label) cp\(seq+1)/3: \(Int(d))m away (need <=50m), acc=\(Int(accuracy))m")
            }
            if d <= 50 && accuracy <= 100 {
                checkpointProgress[stopIdx] = seq + 1
                nativeLog("BUS-DETECT", "Stop \(stop.label) checkpoint \(seq+1)/3 HIT (\(Int(d))m)")
                if seq == 2 && stopIdx + 1 < r.stops.count {
                    let next = r.stops[stopIdx + 1]
                    let devTag = r.deviceId.isEmpty ? "" : " [\(r.deviceId)]" + (r.deviceLabel.isEmpty ? "" : " (\(r.deviceLabel))")
                    let msg = "\u{1F4F1}\(devTag) on bus, heading to \(next.label)."
                    if r.followerOn && !r.topic.isEmpty {
                        nativeLog("NTFY", "Sending on-bus: \(msg)")
                        NtfyClient.post(topic: r.topic, message: msg) { }
                    } else {
                        nativeLog("NTFY", "Suppressed on-bus (follower alerts off): \(msg)")
                    }
                    onBusStop = next.label
                    // v88 (P3): D13 snapshot + AM delay measure,
                    // persisted at the fire moment.
                    tripOnBus(ride: r, departed: stop)
                    persist()
                    pushSync(toast: nil)
                }
            }
        }
        if shouldLog { lastCpLogAt = now }
    }

    /// v61: true when this ride carries a My Home Stop point.
    private func hasHomePoint(ride r: RideState) -> Bool {
        return r.homeLat != 0 && r.homeLng != 0
    }

    /// v61: the got-off ending sequence, factored out of arrive() so the
    /// walk-home phase can run it at the true end: mark ending, post the
    /// off-bus line, finalize on completion if the ride is unchanged.
    /// Repeat calls on an ending/ended ride are ignored.
    private func runGotOffEnding(ride r: RideState, devTag: String) {
        guard !r.ending, !r.ended else { return }
        let offMsg = "📱\(devTag) off bus. Tracking stopped."
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            r.ending = true
            if self.ride === r {
                self.persist()
            } else {
                r.revision += 1
                RideStore.save(r)
            }
            let endingRideId = r.rideId
            let endingRevision = r.revision
            var offTaskID: UIBackgroundTaskIdentifier = .invalid
            offTaskID = UIApplication.shared.beginBackgroundTask(withName: "ntfy-offbus") {
                UIApplication.shared.endBackgroundTask(offTaskID)
            }
            NtfyClient.post(topic: r.topic, message: offMsg) { [weak self] in
                DispatchQueue.main.async { self?.nativeLog("NTFY", "Sent: \(offMsg)") }
                UIApplication.shared.endBackgroundTask(offTaskID)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    // Finalize ENDED only if the live ride is
                    // still exactly the one that was ending.
                    guard let cur = self.ride, cur === r,
                          cur.rideId == endingRideId,
                          cur.revision == endingRevision else {
                        self.nativeLog("SYS", "got-off finalize skipped (state changed)")
                        return
                    }
                    cur.ending = false
                    cur.ended = true
                    cur.endedAt = Int(Date().timeIntervalSince1970 * 1000)
                    cur.endReason = "got-off"
                    cur.revision += 1
                    EndedStore.save(cur)
                    RideStore.clear()
                    // End the Live Activity with the ride
                    // (immediate dismissal): this finalize
                    // retires the ride, so nothing else ends it.
                    LiveActivityManager.shared.end(rideId: cur.rideId)
                    self.markPositionInactive(ride: cur)
                    self.ride = nil
                    self.nearCounts = []
                    self.manager.stopUpdatingLocation()
                    self.removeStartNote()
                    self.nativeLog("SNAP", self.snapLogLine(ride: cur, state: "ended"))
                    self.jsEval?("if (typeof nativeNoRide === 'function') { try { nativeNoRide(); } catch(e){} }")
                }
            }
        }
    }

    /// v61: got-off with a home point set — the ride stays live until
    /// the phone reaches the home point (My Home Stop, H1/H4). v62
    /// (H4 revision): publishing continues through the walk, exactly
    /// as during a ride.
    private func enterWalkPhase(ride r: RideState) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.ride === r else { return }
            r.walkPhase = true
            self.homeNearCount = 0
            self.homeArrived = false
            self.persist()
            // v62 (H4 revision): no mark-inactive here — the walk
            // publishes exactly like a ride; the record closes at the
            // true end (teardown / finalize).
            LiveActivityManager.shared.start(ride: r)
            self.nativeLog("WALK", "walk-home phase started - publishing as usual until home")
        }
    }

    /// v61: in the walk phase, fixes test ONLY the home point (the
    /// stops' own tier evaluator via SIMP-3: radius 75 m, default
    /// accuracy limit, its own Tier-2 counter). On arrival: the
    /// "home." message, then the deferred got-off ending.
    private func evaluateHomeArrival(loc: CLLocation, accuracy: Double, ride r: RideState) {
        if homeArrived { return }
        var counter = homeNearCount
        let res = testArrivalTierCore(tLat: r.homeLat, tLng: r.homeLng, radius: 75, limit: 50,
                                      counter: &counter, lat: loc.coordinate.latitude,
                                      lng: loc.coordinate.longitude, accuracy: accuracy)
        homeNearCount = counter
        guard let res = res else { return }
        homeArrived = true
        nativeLog("WALK", "home arrival tier=\(res.tier) dist=\(Int(res.dist.rounded()))m - running the got-off ending")
        let devTag = r.deviceId.isEmpty ? "" : " [" + r.deviceId + "]" + (r.deviceLabel.isEmpty ? "" : " (" + r.deviceLabel + ")")
        let msg = "📱\(devTag) home."
        if r.followerOn && !r.topic.isEmpty {
            NtfyClient.post(topic: r.topic, message: msg) { [weak self] in
                DispatchQueue.main.async { self?.nativeLog("NTFY", "Sent: \(msg)") }
                self?.runGotOffEnding(ride: r, devTag: devTag)
            }
        } else {
            runGotOffEnding(ride: r, devTag: devTag)
        }
    }

    /// `genuineGps` is true ONLY for the three arrival call sites in
    /// handleLocation (a real GPS fix in normal sequential processing).
    /// markReached() calls with the default false; skipNext(),
    /// snap-forward and the recovery advance never call arrive() at all.
    private func arrive(at idx: Int, genuineGps: Bool = false) {
        guard let r = ride, idx < r.stops.count else { return }
        ensureNearCounts(ride: r)
        if idx >= 0 && idx < nearCounts.count { nearCounts[idx] = 0 }
        onBusStop = nil
        let stop = r.stops[idx]
        stop.reached = true
        // v88: PM delay, measured at the arrival (no allowance,
        // last non-null wins).
        if r.tab == "pm" { tripOnArrival(ride: r, stop: stop) }
        // Phase 4 ENABLE: a genuine GPS arrival REGAINS the ride's
        // recovery credit (persisted by this function's persist()
        // below). No other marking path regains it.
        if genuineGps { r.recoveryCreditAvailable = true }
        let isFinal = idx == r.stops.count - 1
        if r.sound { AlertPlayer.shared.play() }
        vibrate()
        // My Stop format: "📱 [X##] waiting at Stop 1: Mia." (AM) / "got off at" (PM)
        // Regular: "🚌 [X##] at Stop 2: Walking."
        let myStopLabel = (r.tab == "pm") ? r.myStopPm : r.myStopAm
        // stop.label is like "Stop 1: Mia" — extract just the "1" or "I"
        var labelPart = stop.label
        if labelPart.hasPrefix("Stop ") { labelPart = String(labelPart.dropFirst(5)) }
        if let colonIdx = labelPart.firstIndex(of: ":") { labelPart = String(labelPart[..<colonIdx]).trimmingCharacters(in: .whitespaces) }
        // Also handle " (1)" suffix for PM like "Stop I (1)"
        if let parenIdx = labelPart.firstIndex(of: "(") { labelPart = String(labelPart[..<parenIdx]).trimmingCharacters(in: .whitespaces) }
        let isMyStop = !myStopLabel.isEmpty && myStopLabel == labelPart
        nativeLog("STOP", "Arrival: \(stop.label) myStop=\(isMyStop) final=\(isFinal)")
        // Per spec: device ID after emoji, e.g. "🚌 [A82] at Stop 1: Mia."
        // stop.label is like "Stop 1: Mia" (already includes name)
        let devTag = r.deviceId.isEmpty ? "" : " [" + r.deviceId + "]" + (r.deviceLabel.isEmpty ? "" : " (" + r.deviceLabel + ")")
        let msg: String
        let gotOff = isMyStop && r.tab == "pm"
        if isMyStop {
            msg = (r.tab == "pm")
                ? "📱\(devTag) got off at \(stop.label)."
                : "📱\(devTag) waiting at \(stop.label)."
        } else if isFinal {
            msg = "🚌\(devTag) at \(stop.label). Route complete."
        } else {
            msg = "🚌\(devTag) at \(stop.label)."
        }
        postArrivalNotification(message: msg)
        if r.followerOn && !r.topic.isEmpty {
            // The final stop tears down location updates right after this
            // (finishRide), which would let iOS suspend us before the POST
            // completes. A background task keeps us alive until it lands.
            var taskID: UIBackgroundTaskIdentifier = .invalid
            taskID = UIApplication.shared.beginBackgroundTask(withName: "ntfy-post") {
                UIApplication.shared.endBackgroundTask(taskID)
            }
            let fullMsg = msg // device ID already in message per spec
            NtfyClient.post(topic: r.topic, message: fullMsg) { [weak self] in
                DispatchQueue.main.async { self?.nativeLog("NTFY", "Sent: \(fullMsg)") }
                UIApplication.shared.endBackgroundTask(taskID)
                // Auto-stop on "got off" (PM My Stop): journey done.
                // §7 async ending: the got-off post has landed, so mark the
                // ride ending=true BEFORE the off-bus post; if the app dies
                // mid-chain, reconcile() finalizes the interrupted ending.
                if gotOff {
                    // v61: with a My Home Stop point set, got-off opens
                    // the walk-home phase instead of ending the ride;
                    // the ending runs at the true end (runGotOffEnding).
                    guard let self = self else { return }
                    // v88 (P1): freeze + write the trip record HERE, at
                    // the got-off moment — before the walk phase defers
                    // the ending to home arrival (D2/D9 freeze). The
                    // written flag prevents any re-write at home arrival.
                    self.writeTripRecord(ride: r, endReason: "got-off")
                    if self.hasHomePoint(ride: r) {
                        self.enterWalkPhase(ride: r)
                    } else {
                        self.runGotOffEnding(ride: r, devTag: devTag)
                    }
                }
            }
        } else {
            nativeLog("NTFY", "skipped followerOn=\(r.followerOn) topicSet=\(!r.topic.isEmpty)")
        }
        persist()
        pushSync(toast: "\(stop.label) reached")
        if !r.walkPhase && firstUnreached(r) == -1 { finishRide() }
    }

    private func vibrate() {
        // Approximates Android's [260,120,260,120,420] waveform.
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    /// Quiet (no sound) local confirmation that tracking started, posted
    /// on the first GPS fix so it can include the real accuracy — the iOS
    /// counterpart of Android's foreground-service notification line.
    /// Local only: never sent to ntfy (follower formats stay untouched).
    private func postStartNotification(accuracy: Double, ride r: RideState) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "St Cecilia"
        let route = r.tab == "pm" ? "PM" : "AM"
        let reached = r.stops.filter { $0.reached }.count
        var body = "Tracking started — \(route) route · Stop \(reached) of \(r.stops.count) · ±\(Int(accuracy.rounded()))m"
        let next = firstUnreached(r)
        if next >= 0 { body += " · Next: \(r.stops[next].label)" }
        content.body = body
        content.sound = nil
        let req = UNNotificationRequest(
            identifier: Self.startNotificationID,
            content: content, trigger: nil)
        let isUpdate = startNotificationShownAccuracy != nil
        center.add(req) { error in
            if let error = error {
                self.nativeLog("SYS", "ride-start notification FAILED: \(error.localizedDescription)")
            } else {
                self.startNotificationShownAccuracy = Int(accuracy.rounded())
                self.nativeLog("SYS", "ride-start notification \(isUpdate ? "updated" : "posted"): \(body)")
            }
        }
    }

    private func postArrivalNotification(message: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "St Cecilia"
        content.body = message
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "stc.arrival.\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        center.add(req)
    }

    /// v46: tell the user when the off-stop check ends a scheduled
    /// ride (hard cutoff + notification). Mirrors
    /// postArrivalNotification; own identifier prefix.
    private func postOffStopNotification() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "St Cecilia"
        content.body = "Scheduled ride ended — off time reached."
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "stc.schedoff.\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        center.add(req)
    }

    func pushSync(toast: String?) {
        guard let r = ride else { return }
        var payload: [String: Any] = [
            "reached": r.stops.map { $0.reached },
            "skipped": r.stops.map { $0.skipped },
            "next": firstUnreached(r)
        ]
        if let obs = onBusStop {
            payload["onBus"] = obs
            nativeLog("BUS-DETECT", "Sync includes onBus: \(obs)")
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let b64 = data.base64EncodedString()
        jsEval?("if (typeof nativeSync === 'function') { try { nativeSync('\(b64)',\(jsLiteral(toast))); } catch(e){} }")
    }

    private func jsLiteral(_ s: String?) -> String {
        guard let s = s else { return "null" }
        var out = "\""
        for ch in s {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            default: out.append(ch)
            }
        }
        out += "\""
        return out
    }

    // MARK: - v55 SLC auto-start

    /// Arm/disarm significant-location-change monitoring. Callers:
    /// ScheduleManager.apply (the config push) passes the schedule
    /// toggle; didFinishLaunching re-asserts from the stored toggle.
    // MARK: - v56 idle check-ins
    //
    // On the wakes the app already gets (user opens, background
    // refresh, SLC events, location relaunches), the native side
    // writes {tag, label, app, lat, lng, acc, ts, batt?, chg, src}
    // to the checkins branch beside the position branches — never
    // touching ride positions, followers or ride state. Idle only:
    // no writes while a ride is live; an SLC wake that starts a
    // ride writes none; the follower-alerts toggle governs, like
    // every other report this phone makes. History is kept (the
    // watcher page browses the last 30 days); there is no prune.
    // A check-in always carries a FRESH fix: collection windows
    // are short (~8 s, early finish at <=50 m) and a fix coarser
    // than 500 m counts as no fix at all.

    /// The stored page config carrying the writer inputs (fbBase /
    /// fbPath / deviceId / deviceLabel / followerOn), page-free.
    private func chkConfig() -> RideState? {
        for page in ["pm", "am"] {
            if let jsonStr = ScheduleManager.shared.configJSON(forTab: page),
               let data = jsonStr.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let cfg = RideState(json: obj)
                if !cfg.fbBase.isEmpty, !cfg.fbPath.isEmpty, !cfg.deviceId.isEmpty { return cfg }
            }
        }
        return nil
    }


    // MARK: - v57 log-request poll (LOGREQ)
    // Background half of the test-alerts Log requests feature: on
    // the wakes this app already gets (background refresh, SLC
    // wakes), read this phone's logRequests record from the stored
    // config and ring ONE doorbell per request ("Logs requested —
    // tap to send"). The tap opens the app and the PAGE sends the
    // logs (the merged export is page-assembled; there is no silent
    // native send). Requests older than 24 h are ignored. The poll
    // is NOT gated on the follower toggle or the auto-send toggle:
    // a request is a deliberate act (combined spec C1).

    private var logReqRungKey: String { "stcecilia_logreq_rung" }

    func logReqPoll(completion: (() -> Void)? = nil) {
        guard let cfg = chkConfig() else { completion?(); return }
        let parent = cfg.fbPath.split(separator: "/").dropLast().joined(separator: "/")
        guard !parent.isEmpty else { completion?(); return }
        // v58: Phone Presence poll stamp — every poll stamps,
        // request or not (bare epoch-ms at presence/<tag>/poll;
        // the page writes the sibling 'page' child).
        FirebaseClient.putValue(base: cfg.fbBase, fullPath: parent + "/presence/" + cfg.deviceId + "/poll", value: Int64(Date().timeIntervalSince1970 * 1000))
        // v59: Presence Toggle State — the follower-alerts toggle
        // rides beside the poll stamp (cfg.followerOn, ungated).
        FirebaseClient.putBool(base: cfg.fbBase, fullPath: parent + "/presence/" + cfg.deviceId + "/alerts", value: cfg.followerOn)
        FirebaseClient.get(base: cfg.fbBase, fullPath: parent + "/logRequests/" + cfg.deviceId) { [weak self] status, obj in
            guard let self = self else { completion?(); return }
            if status == 200, let obj = obj, let reqAt = obj["requestedAt"] as? NSNumber {
                let reqMs = reqAt.doubleValue
                if Date().timeIntervalSince1970 * 1000 - reqMs <= 86_400_000,
                   UserDefaults.standard.double(forKey: self.logReqRungKey) != reqMs {
                    let content = UNMutableNotificationContent()
                    content.title = "Logs requested"
                    content.body = "Tap to send this phone's logs"
                    content.sound = .default
                    let req = UNNotificationRequest(identifier: "logreq-\(reqMs)", content: content, trigger: nil)
                    UNUserNotificationCenter.current().add(req)
                    UserDefaults.standard.set(reqMs, forKey: self.logReqRungKey)
                    self.nativeLog("LOGREQ", "doorbell rung for log request")
                }
            }
            // v60: the same wake also checks for panel start/locate
            // requests; the chain's completion fires at its end.
            self.remoteChecks(cfg: cfg, parent: parent, completion: completion)
        }
    }

    // MARK: - v60 remote start + locate (REMOTESTART / LOCATE)
    // Panel v2.36 writes startRequests/<tag> and locateRequests/<tag>
    // ({requestedAt, app}, 60-minute life). Every wake that runs the
    // log-request poll also checks both. A start self-starts the ride
    // through the proven startRide path (route half by this phone's
    // Toronto clock), posts the "Ride started from the panel" banner,
    // and acks back ON the record — {status, at, dark} — LEAVING the
    // record settled for the panel to clear once shown (R1). Alerts
    // off still starts: the ride runs dark (S5). A locate answers
    // silently with a fresh fix at the panel-only locate/<tag>
    // record, tagged with the request it answers (reqAt).

    private var startRungKey: String { "stcecilia_start_rung" }
    private var locCollecting = false
    private var locBestFix: CLLocation?
    private var locCfg: RideState?
    private var locParent = ""
    private var locReqMs: Double = 0
    private var locCompletion: (() -> Void)?
    private var locDeadline: DispatchWorkItem?
    private var locSawSlcBatch = false

    private func remoteChecks(cfg: RideState, parent: String, completion: (() -> Void)?) {
        FirebaseClient.get(base: cfg.fbBase, fullPath: parent + "/startRequests/" + cfg.deviceId) { [weak self] status, obj in
            guard let self = self else { completion?(); return }
            self.handleStartRequest(cfg: cfg, parent: parent, status: status, obj: obj)
            self.locateCheck(cfg: cfg, parent: parent, completion: completion)
        }
    }

    private func handleStartRequest(cfg: RideState, parent: String, status: Int?, obj: [String: Any]?) {
        guard status == 200, let obj = obj, obj["status"] == nil,
              let reqAt = obj["requestedAt"] as? NSNumber else { return }
        let reqMs = reqAt.doubleValue
        if Date().timeIntervalSince1970 * 1000 - reqMs > 3_600_000 { return }
        let appSlug = cfg.fbPath.split(separator: "/").last.map(String.init) ?? ""
        if (obj["app"] as? String) != appSlug { return }
        if UserDefaults.standard.double(forKey: startRungKey) == reqMs { return }
        let dark = !cfg.followerOn
        var statusStr = "started"
        if hasLiveRide {
            statusStr = "already-on-a-ride"
        } else {
            let page = torontoMinutes(Date()) < 720 ? "am" : "pm"
            guard let jsonStr = ScheduleManager.shared.configJSON(forTab: page) else {
                nativeLog("REMOTESTART", "start failed - no stored config for page \(page)")
                return
            }
            pendingStartTrigger = "remote"
            let startedOk = startRide(configJson: jsonStr, scheduled: true) == "started"
            pendingStartTrigger = ""
            guard startedOk else {
                nativeLog("REMOTESTART", "start failed - no stored config for page \(page)")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "Ride started from the panel"
            content.body = "This ride was started remotely from Test Alerts & Phone Presence"
            content.sound = .default
            let req = UNNotificationRequest(identifier: "remotestart-\(reqMs)", content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req)
        }
        let ack: [String: Any] = ["requestedAt": Int64(reqMs), "app": appSlug, "status": statusStr,
                                  "at": Int64(Date().timeIntervalSince1970 * 1000), "dark": dark]
        FirebaseClient.put(base: cfg.fbBase, path: parent + "/startRequests", tag: cfg.deviceId, body: ack) { _ in }
        UserDefaults.standard.set(reqMs, forKey: startRungKey)
        // v87 (A4): the line carries the request's placed time
        // (Toronto, from the panel's own stamp) and its age at
        // pickup, on both the started and already-on-a-ride acks.
        let placedFmt = DateFormatter()
        placedFmt.calendar = Calendar(identifier: .gregorian)
        placedFmt.locale = Locale(identifier: "en_US_POSIX")
        placedFmt.timeZone = TimeZone(identifier: "America/Toronto")!
        placedFmt.dateFormat = "HH:mm:ss"
        let placedStr = placedFmt.string(from: Date(timeIntervalSince1970: reqMs / 1000))
        let ageSec = Int((Date().timeIntervalSince1970 * 1000 - reqMs) / 1000)
        nativeLog("REMOTESTART", "panel start request \(statusStr) placed \(placedStr) age \(ageSec)s\(dark ? " (dark)" : "")")
    }

    private func locateCheck(cfg: RideState, parent: String, completion: (() -> Void)?) {
        FirebaseClient.get(base: cfg.fbBase, fullPath: parent + "/locateRequests/" + cfg.deviceId) { [weak self] status, obj in
            guard let self = self else { completion?(); return }
            guard status == 200, let obj = obj,
                  let reqAt = obj["requestedAt"] as? NSNumber else { completion?(); return }
            let reqMs = reqAt.doubleValue
            if Date().timeIntervalSince1970 * 1000 - reqMs > 3_600_000 { completion?(); return }
            let appSlug = cfg.fbPath.split(separator: "/").last.map(String.init) ?? ""
            if (obj["app"] as? String) != appSlug { completion?(); return }
            // The wake's own fix where the wake carries one (the SLC
            // trigger fix), judged by the check-in sanity bounds.
            if let f = self.slcTriggerFix, f.horizontalAccuracy >= 0, f.horizontalAccuracy <= 500,
               Date().timeIntervalSince(f.timestamp) <= 120 {
                self.locateAnswer(cfg: cfg, parent: parent, fix: f, reqMs: reqMs)
                completion?()
                return
            }
            guard !self.locCollecting, !self.chkCollecting, !self.slcCollecting, !self.slcEvaluating else {
                self.nativeLog("LOCATE", "skip - busy")
                completion?()
                return
            }
            self.locCollecting = true
            self.locBestFix = nil
            self.locCfg = cfg
            self.locParent = parent
            self.locReqMs = reqMs
            self.locCompletion = completion
            self.locSawSlcBatch = false
            self.slcManager.desiredAccuracy = kCLLocationAccuracyBest
            self.slcManager.startUpdatingLocation()
            let deadline = DispatchWorkItem { [weak self] in self?.locFinishCollect() }
            self.locDeadline = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: deadline)
        }
    }

    private func locFinishCollect() {
        guard locCollecting else { return }
        locDeadline?.cancel()
        locDeadline = nil
        locCollecting = false
        slcManager.stopUpdatingLocation()
        slcManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        let completion = locCompletion
        locCompletion = nil
        let sawSlc = locSawSlcBatch
        locSawSlcBatch = false
        let cfg = locCfg
        locCfg = nil
        if let cfg = cfg, let f = locBestFix, f.horizontalAccuracy >= 0, f.horizontalAccuracy <= 500,
           Date().timeIntervalSince(f.timestamp) <= 120 {
            locateAnswer(cfg: cfg, parent: locParent, fix: f, reqMs: locReqMs)
        } else {
            nativeLog("LOCATE", "skip - no fix")
        }
        locBestFix = nil
        completion?()
        if sawSlc { slcWake() }
    }

    private func locateAnswer(cfg: RideState, parent: String, fix: CLLocation, reqMs: Double) {
        let body: [String: Any] = [
            "lat": fix.coordinate.latitude,
            "lng": fix.coordinate.longitude,
            "acc": Int(fix.horizontalAccuracy.rounded()),
            "ts": Int(fix.timestamp.timeIntervalSince1970 * 1000),
            "reqAt": Int64(reqMs),
        ]
        FirebaseClient.put(base: cfg.fbBase, path: parent + "/locate", tag: cfg.deviceId, body: body) { _ in }
        nativeLog("LOCATE", "locate answered acc=\(Int(fix.horizontalAccuracy.rounded()))m")
    }

    /// Shared gates for every check-in attempt: config present,
    /// follower toggle on, no successful write in the last 90 s.
    private func chkGates() -> RideState? {
        guard let cfg = chkConfig() else { nativeLog("CHK", "skip - no config"); return nil }
        guard cfg.followerOn else { nativeLog("CHK", "skip - follower alerts off"); return nil }
        if Date().timeIntervalSince(chkLastWriteAt) < 90 { nativeLog("CHK", "skip - recent write"); return nil }
        return cfg
    }

    /// Check-in attempt with a fix already in hand (SLC-sourced:
    /// the wake's triggering fix, or the fence's judged fix on a
    /// reject — the fence evaluation always runs FIRST).
    private func chkWriteWithFix(source: String, fix: CLLocation?) {
        if hasLiveRide { nativeLog("CHK", "skip - ride live"); return }
        guard let cfg = chkGates() else { return }
        guard let f = fix, f.horizontalAccuracy >= 0, f.horizontalAccuracy <= 500,
              Date().timeIntervalSince(f.timestamp) <= 120 else {
            nativeLog("CHK", "skip - no fix"); return
        }
        chkPut(cfg: cfg, source: source, fix: f, completion: nil)
    }

    /// Check-in attempt that needs a fresh fix: a short collection
    /// on the SLC manager. snapshotIdle is the caller's entry
    /// snapshot (opens): idle-on-arrival writes even when the open
    /// itself then fires a scheduled ride. The collection never
    /// delays ride or activation work — it runs alongside it.
    func chkAttempt(source: String, snapshotIdle: Bool, completion: (() -> Void)? = nil) {
        if !snapshotIdle, hasLiveRide {
            nativeLog("CHK", "skip - ride live")
            completion?()
            return
        }
        guard let cfg = chkGates() else { completion?(); return }
        guard !chkCollecting, !slcCollecting, !slcEvaluating else {
            nativeLog("CHK", "skip - busy")
            completion?()
            return
        }
        chkCollecting = true
        chkBestFix = nil
        chkSource = source
        chkCfg = cfg
        chkCompletion = completion
        chkSawSlcBatch = false
        slcManager.desiredAccuracy = kCLLocationAccuracyBest
        slcManager.startUpdatingLocation()
        let deadline = DispatchWorkItem { [weak self] in self?.chkFinishCollect() }
        chkDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: deadline)
    }

    private func chkFinishCollect() {
        guard chkCollecting else { return }
        chkDeadline?.cancel()
        chkDeadline = nil
        chkCollecting = false
        slcManager.stopUpdatingLocation()
        slcManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        let completion = chkCompletion
        chkCompletion = nil
        let sawSlc = chkSawSlcBatch
        chkSawSlcBatch = false
        let cfg = chkCfg
        chkCfg = nil
        // v87: stash this cycle's fix for the refresh-start veto.
        if chkSource == "refresh" { refreshFix = chkBestFix }
        if let cfg = cfg, let f = chkBestFix, f.horizontalAccuracy >= 0, f.horizontalAccuracy <= 500 {
            chkPut(cfg: cfg, source: chkSource, fix: f, completion: completion)
        } else {
            nativeLog("CHK", "skip - no fix")
            completion?()
        }
        if sawSlc { slcWake() }
    }

    private func chkPut(cfg: RideState, source: String, fix: CLLocation, completion: (() -> Void)?) {
        let parent = cfg.fbPath.split(separator: "/").dropLast().joined(separator: "/")
        guard !parent.isEmpty else { nativeLog("CHK", "skip - no config"); completion?(); return }
        let tsMs = Int(fix.timestamp.timeIntervalSince1970 * 1000)
        var body: [String: Any] = [
            "tag": cfg.deviceId,
            "label": cfg.deviceLabel,
            "app": "stc",
            "lat": fix.coordinate.latitude,
            "lng": fix.coordinate.longitude,
            "acc": Int(fix.horizontalAccuracy.rounded()),
            "ts": tsMs,
            "src": source,
        ]
        // Battery: an unknown level is OMITTED, never a placeholder.
        let lvl = UIDevice.current.batteryLevel
        var battLog = "-"
        if lvl >= 0 {
            let p = Int((lvl * 100).rounded())
            body["batt"] = p
            battLog = "\(p)%"
        }
        let st = UIDevice.current.batteryState
        body["chg"] = (st == .charging || st == .full)
        let path = parent + "/checkins/" + cfg.deviceId + "/" + torontoDayKey(fix.timestamp)
        FirebaseClient.put(base: cfg.fbBase, path: path, tag: String(tsMs), body: body) { [weak self] code in
            DispatchQueue.main.async {
                if code == 200 {
                    self?.chkLastWriteAt = Date()
                    self?.nativeLog("CHK", "wrote source=\(source) batt=\(battLog) acc=\(Int(fix.horizontalAccuracy.rounded()))m (200)")
                } else {
                    self?.nativeLog("CHK", "FAILED source=\(source) code=\(code ?? -1)")
                }
                completion?()
            }
        }
    }

    /// v87: AppDelegate clears the stashed refresh fix before each
    /// refresh cycle's check-in, so the veto only ever judges a fix
    /// from THIS wake.
    func refreshFixBegin() { refreshFix = nil }

    func updateSlcArming(enabled: Bool) {
        if enabled {
            guard CLLocationManager.significantLocationChangeMonitoringAvailable() else {
                nativeLog("SLC", "SLC monitoring not available on this device")
                return
            }
            slcManager.startMonitoringSignificantLocationChanges()
            if !slcArmed { nativeLog("SLC", "armed (schedule toggle on)") }
            slcArmed = true
            updateGeofenceRegions()
        } else {
            if slcArmed { nativeLog("SLC", "disarmed (schedule toggle off)") }
            slcArmed = false
            slcCollectCancel()
            slcManager.stopMonitoringSignificantLocationChanges()
            stopGeofenceRegions()
        }
    }

    func assertSlcArming() {
        updateSlcArming(enabled: UserDefaults.standard.bool(forKey: "stcecilia_sched_enabled") && slcSwitchOn())
    }

    /// The page's SLC switch, stored by ScheduleManager.apply
    /// from the ride config. Absent = ON. (The key and the gate
    /// shipped in v64; the St Cecilia page gained the switch
    /// itself in web v8.43, v87 round.)
    func slcSwitchOn() -> Bool {
        return UserDefaults.standard.object(forKey: "stcecilia_slc_enabled") as? Bool ?? true
    }

    /// v87: the page's Refresh start switch (St Cecilia web
    /// v8.43), stored by ScheduleManager.apply from the ride
    /// config. Absent = ON.
    func refreshSwitchOn() -> Bool {
        return UserDefaults.standard.object(forKey: "stcecilia_refresh_enabled") as? Bool ?? true
    }

    // MARK: - v87 geofence (Region Monitoring) + refresh start
    //
    // Two 100 m regions feed the SAME AM judgement the SLC wake
    // runs — exiting the home circle, entering the AM My Stop
    // circle. The geofence changes only the wake (spec B1).

    private static let homeRegionID = "v87.home.exit"
    private static let stopRegionID = "v87.stop.enter"

    private func updateGeofenceRegions() {
        guard let cfgJson = ScheduleManager.shared.configJSON(forTab: "am"),
              let data = cfgJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            stopGeofenceRegions()
            return
        }
        let cfg = RideState(json: obj)
        guard cfg.homeLat != 0 || cfg.homeLng != 0,
              let myNum = Int(cfg.myStopAm),
              let myStop = cfg.stops.first(where: { $0.number == myNum }) else {
            // No home point or no AM My Stop: the regions cannot be
            // registered (B5) — the AM judgement never arms either.
            stopGeofenceRegions()
            return
        }
        let home = CLCircularRegion(center: CLLocationCoordinate2D(latitude: cfg.homeLat, longitude: cfg.homeLng), radius: 100, identifier: Self.homeRegionID)
        home.notifyOnEntry = false
        home.notifyOnExit = true
        let stop = CLCircularRegion(center: CLLocationCoordinate2D(latitude: myStop.lat, longitude: myStop.lng), radius: 100, identifier: Self.stopRegionID)
        stop.notifyOnEntry = true
        stop.notifyOnExit = false
        if let old = homeRegion, abs(old.center.latitude - home.center.latitude) < 0.00001, abs(old.center.longitude - home.center.longitude) < 0.00001 {
            // Same circle — keep the existing registration.
        } else {
            if let old = homeRegion { slcManager.stopMonitoring(for: old) }
            homeRegion = home
            slcManager.startMonitoring(for: home)
            nativeLog("SLC", "geofence home-exit region registered (100 m)")
        }
        if let old = stopRegion, abs(old.center.latitude - stop.center.latitude) < 0.00001, abs(old.center.longitude - stop.center.longitude) < 0.00001 {
            // Same circle — keep the existing registration.
        } else {
            if let old = stopRegion { slcManager.stopMonitoring(for: old) }
            stopRegion = stop
            slcManager.startMonitoring(for: stop)
            nativeLog("SLC", "geofence stop-enter region registered (100 m)")
        }
    }

    private func stopGeofenceRegions() {
        if let r = homeRegion { slcManager.stopMonitoring(for: r); homeRegion = nil }
        if let r = stopRegion { slcManager.stopMonitoring(for: r); stopRegion = nil }
    }

    /// A geofence crossing arrived. AM-only (B4): outside the AM
    /// window the event is logged and spent (A5/B1); inside it,
    /// the wake runs the existing SLC evaluation, with the
    /// geofence token as the pending trigger.
    private func slcRegionEvent(identifier: String, entered: Bool) {
        let isHome = identifier == Self.homeRegionID
        let name = isHome ? "home-exit" : "stop-enter"
        let window = ScheduleManager.shared.latestWindow(forTab: "am")
        let nowMin = torontoMinutes(Date())
        guard nowMin >= window.on - 5 && nowMin <= window.off else {
            nativeLog("SLC", "geofence \(name) - outside AM window [\(window.on - 5),\(window.off)] now=\(nowMin), ignored")
            return
        }
        nativeLog("SLC", "geofence \(name) - evaluating AM walk")
        slcWakeSource = isHome ? "geofence-exit" : "geofence-enter"
        slcWake()
    }

    /// B1 already-inside rule: ask iOS for the stop region's
    /// current state; if the phone is already inside, the state
    /// callback treats it as an enter. Called on in-window wakes
    /// that did not themselves start a ride.
    func slcRegionStateCheck() {
        guard let region = stopRegion else { return }
        slcManager.requestState(for: region)
    }

    private func slcRegionDetermined(region: CLRegion, inside: Bool) {
        guard region.identifier == Self.stopRegionID, inside else { return }
        let window = ScheduleManager.shared.latestWindow(forTab: "am")
        let nowMin = torontoMinutes(Date())
        guard nowMin >= window.on - 5 && nowMin <= window.off else { return }
        guard slcArmed, !slcEvaluating, !hasLiveRide else { return }
        nativeLog("SLC", "geofence stop-enter (already inside) - evaluating AM walk")
        slcWakeSource = "geofence-enter"
        slcWake()
    }

    /// v87 refresh start (spec B2/B3): a background-refresh wake
    /// inside the AM window starts the ride on the window alone —
    /// no location test — after the AM occurrence check (a
    /// schedule-family start never fires twice in a morning). The
    /// wake's own fix can veto the start when it places the phone
    /// at school (a driven morning leaves no junk ride). Every
    /// outcome leaves a verdict line (A5).
    func refreshStartEvaluate() {
        let d = UserDefaults.standard
        guard d.bool(forKey: "stcecilia_sched_enabled") else {
            nativeLog("SCHED", "refresh start skipped - schedule disabled")
            return
        }
        let window = ScheduleManager.shared.latestWindow(forTab: "am")
        let nowMin = torontoMinutes(Date())
        let inWindow = nowMin >= window.on - 5 && nowMin <= window.off
        guard refreshSwitchOn() else {
            nativeLog("SCHED", "refresh start skipped - refresh switch off")
            if inWindow { slcRegionStateCheck() }
            return
        }
        if d.bool(forKey: "stcecilia_sched_weekdays") {
            let wd = torontoCalendar.component(.weekday, from: Date())
            if wd == 1 || wd == 7 {
                nativeLog("SCHED", "refresh start skipped - weekend, weekdays-only")
                return
            }
        }
        guard inWindow else {
            nativeLog("SCHED", "refresh start skipped - outside AM window [\(window.on - 5),\(window.off)] now=\(nowMin)")
            return
        }
        guard !hasLiveRide else {
            nativeLog("SCHED", "refresh start skipped - live ride")
            return
        }
        guard !slcEvaluating else {
            nativeLog("SCHED", "refresh start skipped - SLC evaluation in progress")
            return
        }
        guard !schedConsumed(page: "am") else {
            nativeLog("SCHED", "refresh start skipped - AM occurrence consumed")
            return
        }
        var vetoNote = "no fix on this wake - no veto possible"
        if let fix = refreshFix, fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 500,
           Date().timeIntervalSince(fix.timestamp) <= 120,
           let cfgJson = ScheduleManager.shared.configJSON(forTab: "am"),
           let data = cfgJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let cfg = RideState(json: obj)
            if let school = cfg.stops.last {
                let dist = haversine(lat1: fix.coordinate.latitude, lon1: fix.coordinate.longitude, lat2: school.lat, lon2: school.lng)
                if dist <= 250 {
                    nativeLog("SCHED", "refresh start VETOED - at school (dist=\(Int(dist))m <= 250m)")
                    return
                }
                vetoNote = "fix \(Int(dist))m from school - no veto"
            }
        }
        nativeLog("SCHED", "refresh start - starting AM ride (\(vetoNote))")
        pendingStartTrigger = "refresh"
        let started = handleScheduleTap(tab: "am")
        pendingStartTrigger = ""
        if !started || !hasLiveRide {
            nativeLog("SCHED", "refresh start failed - start did not take")
            slcRegionStateCheck()
        }
    }

    private func slcLocations(_ locations: [CLLocation]) {
        if locCollecting {
            // v60: a locate collection owns the SLC manager (<=8 s):
            // batches feed it, never slcWake — the collector's own
            // fixes must not trigger fence evaluations. The wake is
            // re-run once when the collection ends (locSawSlcBatch).
            for loc in locations {
                if loc.horizontalAccuracy >= 0,
                   locBestFix == nil || loc.horizontalAccuracy < locBestFix!.horizontalAccuracy {
                    locBestFix = loc
                }
            }
            locSawSlcBatch = true
            if let b = locBestFix, b.horizontalAccuracy <= 50 { locFinishCollect() }
            return
        }
        if chkCollecting {
            // v56: a check-in collection owns the SLC manager (<=8 s):
            // batches feed it, never slcWake — the collector's own
            // fixes must not trigger fence evaluations. The wake is
            // re-run once when the collection ends (chkSawSlcBatch).
            for loc in locations {
                if loc.horizontalAccuracy >= 0,
                   chkBestFix == nil || loc.horizontalAccuracy < chkBestFix!.horizontalAccuracy {
                    chkBestFix = loc
                }
            }
            chkSawSlcBatch = true
            if let b = chkBestFix, b.horizontalAccuracy <= 50 { chkFinishCollect() }
            return
        }
        if slcCollecting {
            for loc in locations {
                if loc.horizontalAccuracy >= 0,
                   slcBestFix == nil || loc.horizontalAccuracy < slcBestFix!.horizontalAccuracy {
                    slcBestFix = loc
                }
                // v64: AM walk-test speed evidence (PM ignores these).
                if loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 250 {
                    if loc.speed > slcMaxSpeed { slcMaxSpeed = loc.speed }
                    if loc.speed >= 0.3, loc.speed <= 2.5 { slcSawWalk = true }
                }
            }
            if let b = slcBestFix, b.horizontalAccuracy <= 50 { slcFinishCollect() }
            return
        }
        slcTriggerFix = locations.last
        slcWake()
    }

    private func slcFixFailed() {
        if slcCollecting { slcFinishCollect() }
    }

    /// An SLC event arrived (terminated-app relaunch or suspended-app
    /// wake). Gates first — cheap checks before spending the 20 s fix
    /// window — then a fresh fix, then the page's test: the PM pill
    /// fence (v55) or the AM walk test (v64).
    private func slcWake() {
        guard slcArmed else { return }
        guard !slcEvaluating else { return }
        logReqPoll() // v57: every SLC wake also polls for a log request
        if let r = ride, !r.ended, !r.completed {
            nativeLog("SLC", "wake ignored - live ride \(String(r.rideId.prefix(8)))")
            nativeLog("CHK", "skip - ride live")
            return
        }
        guard slcManager.authorizationStatus == .authorizedAlways else {
            nativeLog("SLC", "wake ignored - location auth not Always")
            chkWriteWithFix(source: "slc", fix: slcTriggerFix)
            return
        }
        let d = UserDefaults.standard
        guard d.bool(forKey: "stcecilia_sched_enabled") else {
            nativeLog("SLC", "wake ignored - schedule disabled")
            chkWriteWithFix(source: "slc", fix: slcTriggerFix)
            return
        }
        if d.bool(forKey: "stcecilia_sched_weekdays") {
            let wd = torontoCalendar.component(.weekday, from: Date())
            if wd == 1 || wd == 7 {
                nativeLog("SLC", "wake ignored - weekend, weekdays-only")
                chkWriteWithFix(source: "slc", fix: slcTriggerFix)
                return
            }
        }
        // v64: the SLC switch (default on) gates every evaluation.
        guard slcSwitchOn() else {
            nativeLog("SLC", "wake ignored - SLC switch off")
            chkWriteWithFix(source: "slc", fix: slcTriggerFix)
            return
        }
        // Page selection: PM keeps priority (the v55 behaviour);
        // the AM walk test judges only when the PM occurrence is
        // not the current one. The windows cannot overlap on sane
        // settings (AM off 10:00, PM on-5 in the late afternoon).
        let nowMin = torontoMinutes(Date())
        let pmWindow = ScheduleManager.shared.latestWindow(forTab: "pm")
        let amWindow = ScheduleManager.shared.latestWindow(forTab: "am")
        let pmCurrent = nowMin >= pmWindow.on - 5 && nowMin <= pmWindow.off && !schedConsumed(page: "pm")
        let amCurrent = nowMin >= amWindow.on - 5 && nowMin <= amWindow.off && !schedConsumed(page: "am")
        let page: String
        if pmCurrent {
            page = "pm"
        } else if amCurrent {
            page = "am"
        } else if nowMin >= pmWindow.on - 5, nowMin <= pmWindow.off {
            nativeLog("SLC", "wake ignored - PM occurrence consumed")
            chkWriteWithFix(source: "slc", fix: slcTriggerFix)
            return
        } else if nowMin >= amWindow.on - 5, nowMin <= amWindow.off {
            nativeLog("SLC", "wake ignored - AM occurrence consumed")
            chkWriteWithFix(source: "slc", fix: slcTriggerFix)
            return
        } else {
            nativeLog("SLC", "wake ignored - outside PM window [\(pmWindow.on - 5),\(pmWindow.off)] now=\(nowMin)")
            chkWriteWithFix(source: "slc", fix: slcTriggerFix)
            return
        }
        slcEvalPage = page
        if page == "pm" {
            nativeLog("SLC", "wake - evaluating (PM window [\(pmWindow.on - 5),\(pmWindow.off)])")
        } else {
            nativeLog("SLC", "wake - evaluating AM walk (AM window [\(amWindow.on - 5),\(amWindow.off)])")
        }
        slcEvaluating = true
        slcCollecting = true
        slcBestFix = nil
        slcMaxSpeed = -1
        slcSawWalk = false
        slcManager.desiredAccuracy = kCLLocationAccuracyBest
        slcManager.startUpdatingLocation()
        let deadline = DispatchWorkItem { [weak self] in self?.slcFinishCollect() }
        slcCollectDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: deadline)
    }

    private func slcCollectCancel() {
        slcCollectDeadline?.cancel()
        slcCollectDeadline = nil
        if slcCollecting {
            slcCollecting = false
            slcManager.stopUpdatingLocation()
            slcManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        }
        slcEvaluating = false
    }

    private func slcFinishCollect() {
        guard slcCollecting else { return }
        slcCollectCancel()
        // v87: capture which wake ran this evaluation, then reset
        // for the next one (a plain SLC delivery is the default).
        let wakeSource = slcWakeSource
        slcWakeSource = "slc"
        guard let fix = slcBestFix else {
            nativeLog("SLC", "fence undecided - no fix in 20s")
            return
        }
        let acc = fix.horizontalAccuracy
        guard acc <= 250 else {
            nativeLog("SLC", "fence undecided - poor fix acc=\(Int(acc))m")
            return
        }
        if slcEvalPage == "am" {
            slcFinishAm(fix: fix, acc: acc, wakeSource: wakeSource)
            return
        }
        guard let cfg = ScheduleManager.shared.configJSON(forTab: "pm"),
              let data = cfg.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            nativeLog("SLC", "no stored PM config - cannot judge fence")
            return
        }
        let stops = RideState(json: obj).stops
        guard !stops.isEmpty else {
            nativeLog("SLC", "no PM stops in config - cannot judge fence")
            return
        }
        let dist = slcPillDistance(fix: fix, stops: stops)
        if dist <= 500 {
            nativeLog("SLC", "fence PASS dist=\(Int(dist))m acc=\(Int(acc))m - starting PM ride")
            pendingSlcStart = true
            pendingStartTrigger = wakeSource
            _ = handleScheduleTap(tab: "pm")
            pendingSlcStart = false
            pendingStartTrigger = ""
        } else {
            nativeLog("SLC", "fence REJECT dist=\(Int(dist))m acc=\(Int(acc))m (>500m from route start line)")
            chkWriteWithFix(source: "slc", fix: slcBestFix)
        }
    }

    /// v64: judge the AM walk test on the collected best fix. All
    /// must hold: a home point is set (no home point, no AM
    /// auto-start); the fix is outside the home point's 75 m ring
    /// (he has left home); the fix is within 250 m of the
    /// home -> My Stop line (the corridor); and the walk test
    /// passes — walking pace seen during the collection, or the
    /// best fix near-stationary at his stop (waiting). Any usable
    /// fix at driving speed (>= 14 km/h) vetoes the start.
    private func slcFinishAm(fix: CLLocation, acc: Double, wakeSource: String) {
        guard let cfgJson = ScheduleManager.shared.configJSON(forTab: "am"),
              let data = cfgJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            nativeLog("SLC", "AM not judged - no stored AM config")
            return
        }
        let cfg = RideState(json: obj)
        guard cfg.homeLat != 0 || cfg.homeLng != 0 else {
            nativeLog("SLC", "AM not judged - no home point set")
            return
        }
        guard let myNum = Int(cfg.myStopAm),
              let myStop = cfg.stops.first(where: { $0.number == myNum }) else {
            nativeLog("SLC", "AM not judged - My Stop '\(cfg.myStopAm)' not in AM config")
            return
        }
        let lat = fix.coordinate.latitude
        let lng = fix.coordinate.longitude
        let homeDist = haversine(lat1: lat, lon1: lng, lat2: cfg.homeLat, lon2: cfg.homeLng)
        guard homeDist > 75 else {
            nativeLog("SLC", "AM REJECT - still at home (homeDist=\(Int(homeDist))m <= 75m)")
            chkWriteWithFix(source: "slc", fix: slcBestFix)
            return
        }
        let lineDist = slcSegmentDistance(fix: fix, lat1: cfg.homeLat, lng1: cfg.homeLng, lat2: myStop.lat, lng2: myStop.lng)
        guard lineDist <= 250 else {
            nativeLog("SLC", "AM REJECT - outside corridor (lineDist=\(Int(lineDist))m > 250m from home-stop line)")
            chkWriteWithFix(source: "slc", fix: slcBestFix)
            return
        }
        if slcMaxSpeed >= 3.9 {
            nativeLog("SLC", "AM REJECT - drive veto (maxSpeed=\(Int(slcMaxSpeed * 3.6))km/h)")
            chkWriteWithFix(source: "slc", fix: slcBestFix)
            return
        }
        let stopDist = haversine(lat1: lat, lon1: lng, lat2: myStop.lat, lon2: myStop.lng)
        let waiting = fix.speed < 0.55 && stopDist <= 250
        guard slcSawWalk || waiting else {
            nativeLog("SLC", "AM REJECT - no walk detected (speed=\(Int(fix.speed * 3.6))km/h stopDist=\(Int(stopDist))m)")
            chkWriteWithFix(source: "slc", fix: slcBestFix)
            return
        }
        nativeLog("SLC", "AM PASS homeDist=\(Int(homeDist))m lineDist=\(Int(lineDist))m acc=\(Int(acc))m \(slcSawWalk ? "walking" : "waiting") - starting AM ride")
        pendingSlcStart = true
        pendingStartTrigger = wakeSource
        _ = handleScheduleTap(tab: "am")
        pendingSlcStart = false
        pendingStartTrigger = ""
    }

    /// v64: distance in metres from the fix to a single segment,
    /// in the same local projection slcPillDistance uses (the fix
    /// is the origin).
    private func slcSegmentDistance(fix: CLLocation, lat1: Double, lng1: Double, lat2: Double, lng2: Double) -> Double {
        let lat0 = fix.coordinate.latitude
        let lng0 = fix.coordinate.longitude
        let mpdLng = 111320.0 * cos(lat0 * .pi / 180.0)
        let mpdLat = 110540.0
        let ax = (lng1 - lng0) * mpdLng, ay = (lat0 - lat1) * mpdLat
        let bx = (lng2 - lng0) * mpdLng, by = (lat0 - lat2) * mpdLat
        let dx = bx - ax, dy = by - ay
        let l2 = dx * dx + dy * dy
        var t = 0.0
        if l2 > 0 { t = max(0, min(1, -(ax * dx + ay * dy) / l2)) }
        return hypot(ax + t * dx, ay + t * dy)
    }

    /// Distance in metres from the fix to the pill's centre line:
    /// the polyline through the PM stops in order, grown stop-by-stop
    /// until it reaches at least 1500 m. Round caps fall out of the
    /// point-to-segment distance at the line's ends; a single-stop
    /// config degrades to the distance to that stop.
    private func slcPillDistance(fix: CLLocation, stops: [RideStop]) -> Double {
        let lat0 = fix.coordinate.latitude
        let lng0 = fix.coordinate.longitude
        let mpdLng = 111320.0 * cos(lat0 * .pi / 180.0)
        let mpdLat = 110540.0
        func xy(_ lat: Double, _ lng: Double) -> (Double, Double) {
            ((lng - lng0) * mpdLng, (lat0 - lat) * mpdLat)
        }
        var pts: [(Double, Double)] = []
        var cum = 0.0
        for (i, s) in stops.enumerated() {
            pts.append(xy(s.lat, s.lng))
            if i > 0 {
                let a = stops[i - 1]
                cum += haversine(lat1: a.lat, lon1: a.lng, lat2: s.lat, lon2: s.lng)
                if cum >= 1500 { break }
            }
        }
        if pts.count == 1 {
            let p = pts[0]
            return hypot(p.0, p.1)
        }
        var best = Double.greatestFiniteMagnitude
        for i in 1..<pts.count {
            let a = pts[i - 1], b = pts[i]
            let dx = b.0 - a.0, dy = b.1 - a.1
            let l2 = dx * dx + dy * dy
            var t = 0.0
            if l2 > 0 { t = max(0, min(1, -(a.0 * dx + a.1 * dy) / l2)) }
            best = min(best, hypot(a.0 + t * dx, a.1 + t * dy))
        }
        return best
    }

    /// v55: end an SLC-started ride that reached no stop within
    /// 15 minutes of its start. Ends as ENDED (reason "slc-abandon"),
    /// mirroring the skip-final ending; the occurrence was already
    /// consumed at start, so nothing can resurrect the ride.
    @discardableResult
    private func checkSlcAbandon() -> Bool {
        // v87 (spec C): the abandon covers every auto start, keyed
        // on the persisted startTrigger; slcStarted still counts
        // for a ride an older build started. Manual / open / remote
        // starts stay exempt — a person started those.
        let autoTriggers: Set<String> = ["slc", "geofence-exit", "geofence-enter", "refresh"]
        guard let r = ride, (r.slcStarted || autoTriggers.contains(r.startTrigger)), !r.completed, !r.ended else { return false }
        guard !r.stops.contains(where: { $0.reached }) else { return false }
        let nowMs = Int(Date().timeIntervalSince1970 * 1000)
        guard nowMs - r.startedAt >= 900_000 else { return false }
        nativeLog("SLC", "abandon ride=\(String(r.rideId.prefix(8))) trigger=\(r.startTrigger.isEmpty ? "slc" : r.startTrigger) - no stop reached in 15 min")
        // v88: the abandon is an ending like any other — freeze the
        // record + card before the ended record is saved below.
        writeTripRecord(ride: r, endReason: "slc-abandon")
        postAbandonNotification()
        r.ended = true
        r.endedAt = nowMs
        r.endReason = "slc-abandon"
        r.revision += 1
        EndedStore.save(r)
        RideStore.clear()
        // StC has no teardownLiveRide() helper — the teardown is
        // inlined, exactly as this app's skip-final ending does it.
        LiveActivityManager.shared.end(rideId: r.rideId)
        markPositionInactive(ride: r)
        ride = nil
        nearCounts = []
        manager.stopUpdatingLocation()
        removeStartNote()
        nativeLog("SNAP", snapLogLine(ride: r, state: "ended"))
        jsEval?("if (typeof nativeNoRide === 'function') { try { nativeNoRide(); } catch(e){} }")
        return true
    }

    /// v55: tell the user when the abandon check ends an SLC-started
    /// ride. Mirrors postOffStopNotification; own identifier prefix.
    private func postAbandonNotification() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "St Cecilia"
        content.body = "Ride ended — no stops reached."
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "slcabandon.\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        center.add(req)
    }

    /// v55 (F2): at a real foreground, adopt the Live Activity of a
    /// live ride (e.g. one the SLC evaluator started in the
    /// background, where the start attempt cannot succeed). Start
    /// hook ONLY \u2014 unlike adoptLiveActivityOnLaunch it never
    /// sweeps, so a completed card's linger is never cut here.
    func adoptLiveRideActivityOnForeground() {
        if let r = ride, !r.completed, !r.ended {
            LiveActivityManager.shared.start(ride: r)
        }
    }
}

// MARK: - CLLocationManagerDelegate

extension LocationTracker: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, let r = ride else { return }
        // Phase 4 ENABLE: evaluate the armed restore-recovery
        // check on this first fresh fix, before the invalid-accuracy
        // guard below (an invalid/poor first fresh fix still logs
        // poor-accuracy). If an advance is applied, handleLocation
        // below continues processing this same fix against the NEW
        // next stop. handleLocation sets lastFixTime right after.
        let recoveryWasArmed = recoveryArmed
        evaluateRecoveryIfArmed(loc: loc, ride: r)
        recoveryJudgedThisFix = recoveryWasArmed && !recoveryArmed
        // horizontalAccuracy < 0 means invalid on iOS.
        guard loc.horizontalAccuracy >= 0 else { return }
        // v46: off-stop evaluation, throttled to once per Toronto
        // minute; if it ended the ride, this fix has nothing to do.
        let stamp = "\(torontoDayKey(Date()))-\(torontoMinutes(Date()))"
        if stamp != lastOffCheckStamp {
            lastOffCheckStamp = stamp
            if checkScheduleOff() { return }
        }
        handleLocation(loc, accuracy: loc.horizontalAccuracy, ride: r)
    }

    func locationManager(_ manager: CLLocationManager,
                         didFailWithError error: Error) {
        // Ignore transient GPS errors; the next fix will come.
        nativeLog("GPS", "error: \(error.localizedDescription)")
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        nativeLog("SYS", "auth changed: \(CLLocationManager.authorizationStatus().rawValue)")
        if CLLocationManager.authorizationStatus() == .authorizedAlways,
           let cfg = pendingConfig {
            pendingConfig = nil
            if startRide(configJson: cfg) == "started" {
                onAutoStarted?()
                pushSync(toast: nil)
            }
        }
    }
}


/// v55: delegate for the SLC manager ONLY. The ride manager's
/// delegate methods live on LocationTracker itself; SLC traffic never
/// touches them (the ride delegate drops fixes when no ride is live,
/// which is exactly why the fence fix is collected here instead).
private final class SlcLocationDelegate: NSObject, CLLocationManagerDelegate {
    var onLocations: (([CLLocation]) -> Void)?
    var onFailure: (() -> Void)?
    // v87: geofence (Region Monitoring) callbacks.
    var onRegion: ((String, Bool) -> Void)?
    var onRegionState: ((CLRegion, Bool) -> Void)?
    var onRegionFail: ((String) -> Void)?
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        onLocations?(locations)
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        onFailure?()
    }
    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        onRegion?(region.identifier, true)
    }
    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        onRegion?(region.identifier, false)
    }
    func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        onRegionState?(region, state == .inside)
    }
    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        onRegionFail?(region?.identifier ?? "?")
    }
}

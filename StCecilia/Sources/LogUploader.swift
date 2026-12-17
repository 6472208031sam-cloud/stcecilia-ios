import Foundation

/// v89: native background log upload.
///
/// Why: the v88 quiet log send ran as a page fetch. At a ride ending
/// iOS suspends the app before the ~491 KB PUT settles — the fetch
/// never resolves or rejects, no FAILED line is written, and the send
/// silently never lands (Dec 15/16 evidence: ride-end sends stopped
/// landing after Dec 13 while rides and trip writes continued; a
/// foreground Send logs tap landed instantly). The page still
/// composes the slot record (page log entries live only in page
/// localStorage), but the transport moves here: a background
/// URLSession upload that the system transfer daemon finishes after
/// suspension. The slot format is unchanged — the same record JSON
/// the page PUTs today, whole-record overwrite per send.
///
/// Page contract (bridge methods in NativeBridge; the page
/// feature-detects and calls the granular handoff directly):
///   logUploadBegin(metaJson) -> true | "duplicate" | false
///   logUploadChunk(text) -> Bool
///   logUploadCommit() -> "started" | "duplicate" | "error"
///   getPendingLogOutcomes() -> [outcome]
///   ackLogOutcome(settleId) -> Bool
///   cancelPendingLogUploads() -> Bool
/// Begin "duplicate": a committed upload already owns this
/// settleId — the page marks in-flight and sends nothing further
/// (a fetch fallback would re-send the same record and could mint
/// a spurious FAILED line). Begin false: invalid meta or IO
/// failure — the page falls back to its fetch path. Meta (page ->
/// native): {settleId, slotUrl, sentAt, reasons[], rideId, reqAt,
/// bodyBytes}; bodyBytes is the body's UTF-8 byte count, computed
/// page-side.
/// Outcome (native -> page): {settleId, ok, httpStatus, reasons[],
/// rideId (null when none), reqAt, sentAt, completedAt}. Native
/// nudges the page with nativeLogSendOutcome() when an outcome lands.
///
/// Durable registry (Application Support/logupload/):
///   <name>.meta.json    committed upload intent — the synchronous
///                       dedupe authority (getAllTasks is async and
///                       cannot answer a bridge prompt)
///   <name>.body         the JSON body file (background uploads must
///                       come from a file)
///   <name>.outcome.json completion outcome, deleted only on page ack
/// <name> is the settleId with non-filename-safe characters folded
/// to "_". Uploads serialize single-flight FIFO (compose order), so
/// slot writes can never land out of order.
///
/// Force-quit: iOS cancels background transfers and will not relaunch
/// the app for them. Pending files persist; on the next manual launch
/// reconcile re-creates the upload from the body file, and a
/// cancelled completion re-queues instead of minting a failure. Net
/// behaviour: the send waits for the next open — identical to v88,
/// never worse. Process death without force-quit: transfers continue
/// under the system daemon; completion relaunches the app via
/// handleEventsForBackgroundURLSession.
final class LogUploader: NSObject {
    static let shared = LogUploader()

    /// Permanent background-session identifier. Tasks reconnect
    /// across app updates only under the same identifier — never
    /// change this string.
    static let sessionIdentifier = "io.github.stcecilia.logupload"

    // MARK: - Registry model

    private struct Meta {
        var settleId: String
        var slotUrl: String
        var sentAt: Int
        var reasons: [String]
        var rideId: String
        var reqAt: Int
        var bodyBytes: Int
        var committed: Bool
        var superseded: Bool
        var state: String // "queued" | "inflight"
        var createdAt: Int

        func toJSON() -> [String: Any] {
            return [
                "settleId": settleId,
                "slotUrl": slotUrl,
                "sentAt": sentAt,
                "reasons": reasons,
                "rideId": rideId,
                "reqAt": reqAt,
                "bodyBytes": bodyBytes,
                "committed": committed,
                "superseded": superseded,
                "state": state,
                "createdAt": createdAt
            ]
        }

        init?(json: [String: Any]) {
            guard let sid = json["settleId"] as? String, !sid.isEmpty,
                  let url = json["slotUrl"] as? String, !url.isEmpty else { return nil }
            settleId = sid
            slotUrl = url
            sentAt = Self.intVal(json["sentAt"])
            reasons = (json["reasons"] as? [String]) ?? []
            rideId = json["rideId"] as? String ?? ""
            reqAt = Self.intVal(json["reqAt"])
            bodyBytes = Self.intVal(json["bodyBytes"])
            committed = json["committed"] as? Bool ?? false
            superseded = json["superseded"] as? Bool ?? false
            state = json["state"] as? String ?? "queued"
            createdAt = Self.intVal(json["createdAt"])
        }

        init(settleId: String, slotUrl: String, sentAt: Int, reasons: [String],
             rideId: String, reqAt: Int, bodyBytes: Int) {
            self.settleId = settleId
            self.slotUrl = slotUrl
            self.sentAt = sentAt
            self.reasons = reasons
            self.rideId = rideId
            self.reqAt = reqAt
            self.bodyBytes = bodyBytes
            self.committed = false
            self.superseded = false
            self.state = "queued"
            self.createdAt = Int(Date().timeIntervalSince1970 * 1000)
        }

        static func intVal(_ v: Any?) -> Int {
            if let n = v as? NSNumber { return n.intValue }
            if let i = v as? Int { return i }
            if let d = v as? Double { return Int(d) }
            return 0
        }
    }

    private struct Outcome {
        var settleId: String
        var ok: Bool
        var httpStatus: Int
        var reasons: [String]
        var rideId: String
        var reqAt: Int
        var sentAt: Int
        var completedAt: Int

        func toJSON() -> [String: Any] {
            return [
                "settleId": settleId,
                "ok": ok,
                "httpStatus": httpStatus,
                "reasons": reasons,
                "rideId": rideId.isEmpty ? NSNull() : rideId,
                "reqAt": reqAt,
                "sentAt": sentAt,
                "completedAt": completedAt
            ]
        }

        init?(json: [String: Any]) {
            guard let sid = json["settleId"] as? String, !sid.isEmpty else { return nil }
            settleId = sid
            ok = json["ok"] as? Bool ?? false
            httpStatus = Meta.intVal(json["httpStatus"])
            reasons = (json["reasons"] as? [String]) ?? []
            rideId = json["rideId"] as? String ?? ""
            reqAt = Meta.intVal(json["reqAt"])
            sentAt = Meta.intVal(json["sentAt"])
            completedAt = Meta.intVal(json["completedAt"])
        }

        init(meta: Meta, ok: Bool, httpStatus: Int) {
            settleId = meta.settleId
            self.ok = ok
            self.httpStatus = httpStatus
            reasons = meta.reasons
            rideId = meta.rideId
            reqAt = meta.reqAt
            sentAt = meta.sentAt
            completedAt = Int(Date().timeIntervalSince1970 * 1000)
        }
    }

    // MARK: - State (all guarded by `queue`)

    private let queue = DispatchQueue(label: "logupload.registry")
    private var session: URLSession?
    private var inFlightSettleId: String?
    private var backgroundHandler: (() -> Void)?
    private var finishEventsSeen = false

    // Open page->native handoff (begin..commit). Bridge calls arrive
    // on the main thread; they funnel through `queue` synchronously.
    private var handoffMeta: Meta?
    private var handoffHandle: FileHandle?
    private var handoffBytes = 0

    private override init() { super.init() }

    // MARK: - Registry files

    private static var dirURL: URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true) else { return nil }
        let dir = base.appendingPathComponent("logupload", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func fileName(for settleId: String) -> String {
        var out = ""
        for ch in settleId {
            if ch.isLetter || ch.isNumber || ch == "." || ch == "-" || ch == "_" {
                out.append(ch)
            } else {
                out.append("_")
            }
        }
        return out.isEmpty ? "upload" : out
    }

    private func metaURL(_ settleId: String) -> URL? {
        return Self.dirURL?.appendingPathComponent(Self.fileName(for: settleId) + ".meta.json")
    }
    private func bodyURL(_ settleId: String) -> URL? {
        return Self.dirURL?.appendingPathComponent(Self.fileName(for: settleId) + ".body")
    }
    private func outcomeURL(_ settleId: String) -> URL? {
        return Self.dirURL?.appendingPathComponent(Self.fileName(for: settleId) + ".outcome.json")
    }

    private func writeJSON(_ obj: [String: Any], to url: URL) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        do { try data.write(to: url, options: .atomic); return true } catch { return false }
    }

    private func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private func loadMetas() -> [Meta] {
        guard let dir = Self.dirURL,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [Meta] = []
        for name in names where name.hasSuffix(".meta.json") {
            if let json = readJSON(dir.appendingPathComponent(name)), let m = Meta(json: json) {
                out.append(m)
            }
        }
        return out
    }

    private func loadOutcomes() -> [Outcome] {
        guard let dir = Self.dirURL,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [Outcome] = []
        for name in names where name.hasSuffix(".outcome.json") {
            if let json = readJSON(dir.appendingPathComponent(name)), let o = Outcome(json: json) {
                out.append(o)
            }
        }
        return out.sorted { $0.completedAt < $1.completedAt }
    }

    private func bodySize(_ settleId: String) -> Int? {
        guard let url = bodyURL(settleId),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return size.intValue
    }

    private func deleteFiles(_ settleId: String, meta: Bool, body: Bool, outcome: Bool) {
        if meta, let u = metaURL(settleId) { try? FileManager.default.removeItem(at: u) }
        if body, let u = bodyURL(settleId) { try? FileManager.default.removeItem(at: u) }
        if outcome, let u = outcomeURL(settleId) { try? FileManager.default.removeItem(at: u) }
    }

    // MARK: - Session

    private func ensureSession() -> URLSession {
        if let s = session { return s }
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.allowsCellularAccess = true
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 3600
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        return s
    }

    // MARK: - Bridge API (synchronous; called from NativeBridge)

    /// true — handoff open, stream chunks. "duplicate" — a committed
    /// upload already owns this settleId; the page marks in-flight
    /// and sends nothing further. false — invalid meta or IO
    /// failure; the page falls back to its fetch path.
    func begin(metaJson: String?) -> Any {
        return queue.sync { () -> Any in
            discardHandoff()
            guard let metaJson = metaJson,
                  let data = metaJson.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var meta = Meta(json: json),
                  meta.bodyBytes > 0,
                  let url = URL(string: meta.slotUrl),
                  url.scheme == "https" else { return false }
            meta.committed = false
            meta.superseded = false
            meta.state = "queued"
            // A committed upload already owns this settleId's files
            // (its body may be mid-transfer): never truncate them.
            // Report "duplicate", not a refusal: the page marks
            // in-flight and sends nothing further — a fetch fallback
            // would re-send the same record.
            if loadMetas().contains(where: { $0.committed && $0.settleId == meta.settleId }) {
                return "duplicate"
            }
            guard let mURL = metaURL(meta.settleId), let bURL = bodyURL(meta.settleId),
                  writeJSON(meta.toJSON(), to: mURL) else { return false }
            FileManager.default.createFile(atPath: bURL.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: bURL) else {
                deleteFiles(meta.settleId, meta: true, body: true, outcome: false)
                return false
            }
            handoffMeta = meta
            handoffHandle = handle
            handoffBytes = 0
            return true
        }
    }

    func chunk(_ text: String?) -> Bool {
        return queue.sync {
            guard handoffMeta != nil, let handle = handoffHandle, let text = text else { return false }
            let data = Data(text.utf8)
            do { try handle.write(contentsOf: data) } catch { return false }
            handoffBytes += data.count
            return true
        }
    }

    /// "started" — committed and queued/in flight. "duplicate" — the
    /// same settle intent (rideId|reqAt) is already committed or has
    /// an unacked outcome; no second task. "error" — handoff invalid
    /// (byte-count mismatch, IO failure); the page falls back to its
    /// fetch path with settle untouched.
    func commit() -> String {
        return queue.sync {
            guard var meta = handoffMeta, let handle = handoffHandle else { return "error" }
            try? handle.close()
            handoffHandle = nil
            handoffMeta = nil
            let settleId = meta.settleId
            // P5: the assembled body must match the expected byte
            // count exactly, or the handoff is discarded whole — a
            // partial body must never become a task.
            guard handoffBytes == meta.bodyBytes, bodySize(settleId) == meta.bodyBytes,
                  let mURL = metaURL(settleId) else {
                deleteFiles(settleId, meta: true, body: true, outcome: false)
                return "error"
            }
            // Dedupe against the on-disk registry (committed metas +
            // unacked outcomes) — the synchronous authority.
            let intentKnown = !(meta.rideId.isEmpty && meta.reqAt == 0)
            if intentKnown {
                let dupMeta = loadMetas().contains {
                    $0.committed && $0.settleId != settleId
                        && $0.rideId == meta.rideId && $0.reqAt == meta.reqAt
                }
                let dupOutcome = loadOutcomes().contains {
                    $0.rideId == meta.rideId && $0.reqAt == meta.reqAt
                }
                if dupMeta || dupOutcome {
                    deleteFiles(settleId, meta: true, body: true, outcome: false)
                    return "duplicate"
                }
            }
            meta.committed = true
            meta.state = "queued"
            meta.createdAt = Int(Date().timeIntervalSince1970 * 1000)
            guard writeJSON(meta.toJSON(), to: mURL) else {
                deleteFiles(settleId, meta: true, body: true, outcome: false)
                return "error"
            }
            _ = ensureSession()
            startNextIfIdle()
            return "started"
        }
    }

    func pendingOutcomes() -> [[String: Any]] {
        return queue.sync { loadOutcomes().map { $0.toJSON() } }
    }

    func ackOutcome(settleId: String?) -> Bool {
        return queue.sync {
            guard let settleId = settleId, !settleId.isEmpty else { return false }
            deleteFiles(settleId, meta: false, body: false, outcome: true)
            return true
        }
    }

    /// Manual-send supersede: the page's manual fetch just landed and
    /// its settleAfterAnySend settled the same ending/request, so
    /// every native intent is moot. In-flight tasks are marked
    /// superseded BEFORE cancel() so their completion mints no
    /// outcome and no FAILED line; queued intents and unacked
    /// outcomes are dropped.
    func cancelPending() -> Bool {
        return queue.sync {
            discardHandoff()
            var cancelIds: [String] = []
            for var m in loadMetas() {
                if m.state == "inflight" {
                    // Marked superseded BEFORE cancel() so the
                    // completion mints no outcome and no FAILED line.
                    m.superseded = true
                    if let u = metaURL(m.settleId) { _ = writeJSON(m.toJSON(), to: u) }
                    cancelIds.append(m.settleId)
                } else {
                    deleteFiles(m.settleId, meta: true, body: true, outcome: false)
                }
            }
            for o in loadOutcomes() {
                deleteFiles(o.settleId, meta: false, body: false, outcome: true)
            }
            if !cancelIds.isEmpty, let s = session {
                s.getAllTasks { tasks in
                    for t in tasks {
                        if let d = t.taskDescription, cancelIds.contains(d) { t.cancel() }
                    }
                }
            }
            return true
        }
    }

    private func discardHandoff() {
        if let handle = handoffHandle { try? handle.close() }
        handoffHandle = nil
        if let meta = handoffMeta {
            deleteFiles(meta.settleId, meta: true, body: true, outcome: false)
        }
        handoffMeta = nil
        handoffBytes = 0
    }

    // MARK: - Queue driver

    /// Starts the FIFO head when no task is in flight. A head whose
    /// body is missing or short mints a failure outcome (the page
    /// refires on its next open) and the next head is tried.
    private func startNextIfIdle() {
        guard inFlightSettleId == nil else { return }
        // Only queued metas start: an inflight meta whose completion
        // is still in transit must not grow a second task — lost
        // inflight metas are re-queued by reconcile first.
        let heads = loadMetas()
            .filter { $0.committed && !$0.superseded && $0.state == "queued" }
            .sorted { ($0.sentAt, $0.createdAt, $0.settleId) < ($1.sentAt, $1.createdAt, $1.settleId) }
        guard var head = heads.first else { return }
        guard let bURL = bodyURL(head.settleId), bodySize(head.settleId) == head.bodyBytes,
              let url = URL(string: head.slotUrl) else {
            finishWithFailure(meta: head, httpStatus: 0)
            startNextIfIdle()
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let task = ensureSession().uploadTask(with: req, fromFile: bURL)
        task.taskDescription = head.settleId
        head.state = "inflight"
        if let u = metaURL(head.settleId) { _ = writeJSON(head.toJSON(), to: u) }
        inFlightSettleId = head.settleId
        task.resume()
    }

    /// Terminal bookkeeping for a completed upload: durable outcome,
    /// native outcome line (true timestamp), page nudge, next head.
    private func finishWithOutcome(meta: Meta, ok: Bool, httpStatus: Int) {
        let outcome = Outcome(meta: meta, ok: ok, httpStatus: httpStatus)
        if let u = outcomeURL(meta.settleId) { _ = writeJSON(outcome.toJSON(), to: u) }
        deleteFiles(meta.settleId, meta: true, body: true, outcome: false)
        if inFlightSettleId == meta.settleId { inFlightSettleId = nil }
        let line: String
        if ok {
            line = "Logs sent (" + meta.reasons.joined(separator: " + ") + ")"
        } else if httpStatus != 0 {
            line = "Logs send FAILED (HTTP \(httpStatus))"
        } else {
            line = "Logs send FAILED (network)"
        }
        LocationTracker.shared.logUploadOutcomeLog(line)
        LocationTracker.shared.nudgeLogSendOutcome()
        startNextIfIdle()
    }

    private func finishWithFailure(meta: Meta, httpStatus: Int) {
        finishWithOutcome(meta: meta, ok: false, httpStatus: httpStatus)
    }

    // MARK: - Launch / background-event reconcile

    /// Called from didFinishLaunchingWithOptions. Creates the
    /// session when committed state exists so completions reconnect,
    /// deletes uncommitted handoff debris, and re-creates uploads
    /// whose tasks vanished (force-quit). A lost in-flight task is
    /// re-queued only once events are known drained (or after a
    /// short grace re-check), never racing a completion that is
    /// still in transit.
    func reconcileAtLaunch() {
        queue.async { self.reconcile(allowRequeueLost: false) }
        queue.asyncAfter(deadline: .now() + 5) { self.reconcile(allowRequeueLost: true) }
    }

    /// AppDelegate's handleEventsForBackgroundURLSession entry.
    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        queue.async {
            self.backgroundHandler = completionHandler
            _ = self.ensureSession()
            self.reconcile(allowRequeueLost: false)
            if self.finishEventsSeen {
                self.callBackgroundHandler()
            }
        }
    }

    private func callBackgroundHandler() {
        if let h = backgroundHandler {
            backgroundHandler = nil
            finishEventsSeen = false
            h()
        }
    }

    private func reconcile(allowRequeueLost: Bool) {
        // Uncommitted handoffs never become tasks (P5); superseded
        // intents without a live task are debris.
        for m in loadMetas() where !m.committed {
            if handoffMeta?.settleId != m.settleId {
                deleteFiles(m.settleId, meta: true, body: true, outcome: false)
            }
        }
        let committed = loadMetas().filter { $0.committed }
        guard !committed.isEmpty else { return }
        let s = ensureSession()
        s.getAllTasks { [weak self] tasks in
            guard let self = self else { return }
            self.queue.async {
                let live = tasks.filter { $0.state == .running || $0.state == .suspended || $0.state == .canceling }
                let liveIds = Set(live.compactMap { $0.taskDescription })
                // Orphan tasks (no registry entry) cannot occur —
                // metas are deleted only after completion — but a
                // task with no meta can never settle, so cancel it.
                let metaIds = Set(self.loadMetas().map { $0.settleId })
                for t in live {
                    if let d = t.taskDescription, !metaIds.contains(d) { t.cancel() }
                }
                var adopted: String? = nil
                for var m in self.loadMetas() where m.committed {
                    if m.superseded {
                        if liveIds.contains(m.settleId) {
                            for t in live where t.taskDescription == m.settleId { t.cancel() }
                        } else {
                            self.deleteFiles(m.settleId, meta: true, body: true, outcome: false)
                        }
                        continue
                    }
                    if liveIds.contains(m.settleId) {
                        if adopted == nil {
                            adopted = m.settleId
                            if m.state != "inflight" {
                                m.state = "inflight"
                                if let u = self.metaURL(m.settleId) { _ = self.writeJSON(m.toJSON(), to: u) }
                            }
                        } else {
                            // Single-flight violated (cannot happen by
                            // construction): cancel the extra; its
                            // cancelled completion re-queues it.
                            for t in live where t.taskDescription == m.settleId { t.cancel() }
                        }
                    } else if m.state == "inflight" && allowRequeueLost {
                        m.state = "queued"
                        if let u = self.metaURL(m.settleId) { _ = self.writeJSON(m.toJSON(), to: u) }
                    }
                }
                if let adopted = adopted {
                    self.inFlightSettleId = adopted
                } else if self.inFlightSettleId != nil, !liveIds.contains(self.inFlightSettleId!) {
                    self.inFlightSettleId = nil
                }
                self.startNextIfIdle()
            }
        }
    }
}

// MARK: - URLSession delegates

extension LogUploader: URLSessionDelegate, URLSessionDataDelegate, URLSessionTaskDelegate {

    /// Sink for the RTDB PUT echo body (~500 KB) — never buffered.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let settleId = task.taskDescription else { return }
        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        queue.async {
            guard let meta = self.loadMetas().first(where: { $0.settleId == settleId }) else {
                if self.inFlightSettleId == settleId { self.inFlightSettleId = nil }
                self.startNextIfIdle()
                return
            }
            if self.inFlightSettleId == settleId { self.inFlightSettleId = nil }
            if meta.superseded {
                // Cancel-supersede: no outcome, no FAILED line — the
                // manual send already settled this intent.
                self.deleteFiles(settleId, meta: true, body: true, outcome: false)
                self.startNextIfIdle()
                return
            }
            if let err = error as NSError?, err.domain == NSURLErrorDomain, err.code == NSURLErrorCancelled {
                // Cancelled without supersede = force-quit (the only
                // other canceller is reconcile's orphan/extra-task
                // cleanup, which re-queues the same way). Re-queue:
                // the upload re-creates from the persisted body.
                var m = meta
                m.state = "queued"
                if let u = self.metaURL(settleId) { _ = self.writeJSON(m.toJSON(), to: u) }
                self.startNextIfIdle()
                return
            }
            let ok = error == nil && (200...299).contains(httpStatus)
            self.finishWithOutcome(meta: meta, ok: ok, httpStatus: httpStatus)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        queue.async {
            // finishEventsSeen stays set until a handler actually
            // consumes it: if handleBackgroundEvents has not run yet
            // (session created in didFinishLaunching first), it
            // calls the stored handler immediately on arrival.
            self.finishEventsSeen = true
            self.reconcile(allowRequeueLost: true)
            self.callBackgroundHandler()
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        queue.async {
            if self.session === session { self.session = nil }
            self.inFlightSettleId = nil
            self.reconcile(allowRequeueLost: true)
        }
    }
}

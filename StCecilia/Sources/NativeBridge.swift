import Foundation
import UIKit

/// Exposes `window.NativeBridge` to the web page with the SAME interface as
/// the Android app: startRide(configJson) -> "started"/"permission_needed"/"error",
/// stopRide(), updateConfig(configJson), getStatus() -> JSON string,
/// hasBackgroundPermission() -> Bool.
///
/// Transport note: iOS's WKScriptMessageHandler (window.webkit.messageHandlers)
/// is fire-and-forget and CANNOT return a value to JavaScript, but the page
/// reads these return values synchronously (exactly like Android's
/// @JavascriptInterface). So the shim below routes calls through a
/// prompt() interception instead: the Swift WKUIDelegate catches prompts with
/// our prefix, runs the call synchronously, and returns a JSON response.
/// This is a well-known WKWebView technique and preserves the exact Android
/// call semantics the page expects.
final class NativeBridge {
    static let shared = NativeBridge()
    static let promptPrefix = "__stc_bridge__::"

    /// Injected at document start so `!!(window.NativeBridge)` is true
    /// before the page's own scripts run.
    static let shimSource = """
    (function() {
      if (window.NativeBridge) return;
      var PREFIX = '__stc_bridge__::';
      function call(method, arg) {
        var payload;
        try { payload = JSON.stringify({m: method, a: (arg === undefined ? null : arg)}); }
        catch (e) { return null; }
        var resp = prompt(PREFIX + payload);
        if (!resp) return null;
        try {
          var o = JSON.parse(resp);
          return (o && o.ok) ? o.v : null;
        } catch (e) { return null; }
      }
      window.NativeBridge = {
        startRide: function(cfg) {
          var r = call('startRide', cfg);
          return (typeof r === 'string') ? r : 'error';
        },
        stopRide: function() { call('stopRide'); },
        markReached: function() { call('markReached'); },
        skipNext: function() { call('skipNext'); },
        updateConfig: function(cfg) { call('updateConfig', cfg); },
        getStatus: function() {
          var r = call('getStatus');
          return (typeof r === 'string') ? r : '';
        },
        hasBackgroundPermission: function() {
          return call('hasBackgroundPermission') === true;
        },
        getNativeLogs: function() {
          // v48: chunked pull — the 5,000-line buffer (~540 KB) is too
          // large for one prompt() return, so the shim walks slices of
          // 200 lines and joins them (same string the page saw before).
          var out = [];
          var from = 0;
          for (var guard = 0; guard < 100; guard++) {
            var r = call('getNativeLogsSlice', String(from));
            if (!r || !r.lines) break;
            for (var i = 0; i < r.lines.length; i++) out.push(r.lines[i]);
            if (r.next === null || r.next === undefined) break;
            from = r.next;
          }
          return out.join('\\n');
        },
        clearNativeLogs: function() { call('clearNativeLogs'); },
        downloadLogs: function(filename, text) {
          // v48: chunked transfer — one giant prompt() argument failed
          // silently at 100+ KB in v47. The shim sends ~24 KB chunks
          // (line-aligned) between begin/present calls; any failed call
          // aborts and returns '' so the page can say so honestly.
          if (call('downloadLogsBegin', filename) !== true) return '';
          var CH = 24000;
          var pos = 0;
          while (pos < text.length) {
            var end = Math.min(text.length, pos + CH);
            if (end < text.length) { var nl = text.lastIndexOf('\\n', end); if (nl > pos) end = nl + 1; }
            if (call('downloadLogsChunk', text.slice(pos, end)) !== true) return '';
            pos = end;
          }
          var r = call('downloadLogsPresent', filename);
          return (typeof r === 'string') ? r : '';
        },
        logUpload: function(metaJson, bodyJson) {
          // v89: hand the composed slot record to native for a
          // background URLSession upload (the page fetch dies when
          // iOS suspends the app at a ride ending). Same chunked
          // pattern as downloadLogs; chunks are surrogate-safe
          // (never split a UTF-16 pair) and the meta carries the
          // body's UTF-8 byte count for native's commit check.
          // Returns 'started' | 'duplicate' | 'error'; the page
          // falls back to its fetch path on 'error'.
          var meta;
          try { meta = JSON.parse(metaJson); } catch (e) { return 'error'; }
          if (!meta || typeof bodyJson !== 'string') return 'error';
          try { meta.bodyBytes = new TextEncoder().encode(bodyJson).length; } catch (e) { return 'error'; }
          if (call('logUploadBegin', JSON.stringify(meta)) !== true) return 'error';
          var CH = 24000;
          var pos = 0;
          while (pos < bodyJson.length) {
            var end = Math.min(bodyJson.length, pos + CH);
            if (end < bodyJson.length) {
              var c = bodyJson.charCodeAt(end - 1);
              if (c >= 0xD800 && c <= 0xDBFF) end -= 1;
            }
            if (call('logUploadChunk', bodyJson.slice(pos, end)) !== true) return 'error';
            pos = end;
          }
          var r = call('logUploadCommit');
          return (typeof r === 'string') ? r : 'error';
        },
        getPendingLogOutcomes: function() {
          var r = call('getPendingLogOutcomes');
          return (r && typeof r.length === 'number') ? r : [];
        },
        ackLogOutcome: function(settleId) { call('ackLogOutcome', settleId); },
        cancelPendingLogUploads: function() { call('cancelPendingLogUploads'); }
      };
    })();
    """

    /// Handles an intercepted bridge prompt; returns the JSON string passed
    /// back to JavaScript: {"ok":true,"v":<value>}.
    func handle(prompt: String) -> String {
        let payload = String(prompt.dropFirst(Self.promptPrefix.count))
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = obj["m"] as? String else {
            return jsonResponse(nil)
        }
        let arg = obj["a"] as? String
        switch method {
        case "startRide":
            return jsonResponse(LocationTracker.shared.startRide(configJson: arg))
        case "stopRide":
            LocationTracker.shared.stopRide()
            return jsonResponse(nil)
        case "markReached":
            LocationTracker.shared.markReached()
            return jsonResponse(nil)
        case "skipNext":
            LocationTracker.shared.skipNext()
            return jsonResponse(nil)
        case "updateConfig":
            LocationTracker.shared.updateConfig(configJson: arg)
            return jsonResponse(nil)
        case "getStatus":
            return jsonResponse(LocationTracker.shared.statusJson())
        case "hasBackgroundPermission":
            return jsonResponse(LocationTracker.shared.hasBackgroundPermission)
        case "getNativeLogs":
            return jsonResponse(LocationTracker.shared.nativeLogsText())
        case "clearNativeLogs":
            LocationTracker.shared.clearNativeLogs()
            return jsonResponse(nil)
        case "getNativeLogsSlice":
            // arg: "<fromLine>"; returns {"lines":[...], "next":<int|null>}
            let fromLine = Int(arg ?? "0") ?? 0
            let lines = LocationTracker.shared.nativeLogsChunk(from: fromLine, count: 200)
            let total = LocationTracker.shared.nativeLogsCount()
            let next: Any = (fromLine + lines.count < total) ? fromLine + lines.count : NSNull()
            return jsonResponse(["lines": lines, "next": next])
        case "downloadLogsBegin":
            Self.downloadBuffer = ""
            return jsonResponse(true)
        case "downloadLogsChunk":
            Self.downloadBuffer += (arg ?? "")
            return jsonResponse(true)
        case "downloadLogsPresent":
            let text = Self.downloadBuffer
            Self.downloadBuffer = ""
            return jsonResponse(Self.presentLogShare(filename: arg, text: text))
        case "downloadLogs":
            // Legacy v47 single-shot path (packed "filename\ntext").
            guard let a = arg, let nl = a.firstIndex(of: "\n") else { return jsonResponse("Download failed.") }
            return jsonResponse(Self.presentLogShare(filename: String(a[a.startIndex..<nl]), text: String(a[a.index(after: nl)...])))
        case "logUploadBegin":
            // v89: open a native background-upload handoff (meta JSON).
            return jsonResponse(LogUploader.shared.begin(metaJson: arg))
        case "logUploadChunk":
            return jsonResponse(LogUploader.shared.chunk(arg))
        case "logUploadCommit":
            // "started" | "duplicate" | "error" (see LogUploader).
            return jsonResponse(LogUploader.shared.commit())
        case "getPendingLogOutcomes":
            return jsonResponse(LogUploader.shared.pendingOutcomes())
        case "ackLogOutcome":
            return jsonResponse(LogUploader.shared.ackOutcome(settleId: arg))
        case "cancelPendingLogUploads":
            return jsonResponse(LogUploader.shared.cancelPending())
        default:
            return jsonResponse(nil)
        }
    }

    /// v47: writes the page-assembled log export to a temp file and
    /// presents the share sheet (Save to Files / Mail / AirDrop). The
    /// shim packs "filename\ntext" into the single bridge argument.
    /// Returns the status string the page toasts.
    /// v48: accumulator for the shim's chunked downloadLogs transfer.
    private static var downloadBuffer = ""

    /// Writes the assembled log export to a temp file and presents
    /// the share sheet (Save to Files / Mail / AirDrop). Returns the
    /// status string the page toasts.
    private static func presentLogShare(filename: String?, text: String) -> String {
        guard let filename = filename, !filename.isEmpty else { return "Download failed." }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do { try text.write(to: url, atomically: true, encoding: .utf8) }
        catch { return "Download failed." }
        DispatchQueue.main.async {
            guard let vc = topViewController() else { return }
            let avc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            avc.popoverPresentationController?.sourceView = vc.view
            vc.present(avc, animated: true)
        }
        return "Share sheet opened."
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }

    private func jsonResponse(_ value: Any?) -> String {
        let dict: [String: Any] = ["ok": true, "v": value ?? NSNull()]
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "{\"ok\":false}"
    }
}

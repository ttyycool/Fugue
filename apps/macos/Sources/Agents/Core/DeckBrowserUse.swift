import AppKit
import Foundation
import Observation
import WebKit

/// One captured `console.*` or `window.onerror` message from a side-panel WKWebView.
public struct DeckBrowserConsoleEntry: Equatable, Sendable {
    public var level: String
    public var message: String
    public var timestampMs: Int64
}

/// One captured `fetch` / `XMLHttpRequest` / static resource request from a side-panel WKWebView.
public struct DeckBrowserNetworkEntry: Equatable, Sendable {
    public var method: String
    public var url: String
    public var status: Int
    public var ok: Bool
    public var durationMs: Int
    public var kind: String
    public var error: String?
    public var timestampMs: Int64
}

/// Pending external-domain navigation awaiting user consent in the side-panel banner.
public struct DeckBrowserDomainApproval: Equatable, Sendable {
    public var host: String
    public var url: String
}

/// Manages isolated side-panel `DeckWebPreviewModel` instances per `(threadKey, pageID)` and
/// executes `fugue browser` automation commands directly on Deck's live `WKWebView` pages.
@MainActor
@Observable
public final class DeckBrowserManager {
    public static let shared = DeckBrowserManager()

    /// Current human-readable description while an agent drives a browser page, nil when idle.
    public var activeAgentStep: String? = nil
    /// Set when the user clicks "停止" on the agent browser banner: refuses subsequent agent actions
    /// until the user clicks "允许继续".
    public var stoppedByUser: Bool = false
    /// When enabled, external domains (outside localhost / 127.0.0.1 / ::1 / *.local / file://)
    /// prompt the user once in the side panel before the agent navigates there.
    public var requireExternalDomainApproval: Bool = false
    /// Active domain-approval request shown in the side panel, if any.
    public var pendingDomainApproval: DeckBrowserDomainApproval? = nil
    /// Hosts already approved by the user for this session (or persisted).
    public var approvedExternalHosts: Set<String> = []

    /// Keyed by `compositeKey(threadKey:pageID:)`.
    @ObservationIgnored private var pages: [String: DeckWebPreviewModel] = [:]
    /// Order of named pages per conversation so the side panel can switch between `--id` tabs.
    public var pageIDsByThread: [String: [String]] = [:]
    @ObservationIgnored private var approvalContinuations: [CheckedContinuation<Bool, Never>] = []

    public init() {}

    public static func compositeKey(threadKey: String, pageID: String) -> String {
        "\(threadKey)::\(pageID)"
    }

    public static func normalizedPageID(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "default" : trimmed
    }

    public static func isLocalURL(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local")
    }

    /// Returns (creating if needed) the isolated `DeckWebPreviewModel` for `(threadKey, pageID)`.
    func model(threadKey: String, pageID: String?, ephemeral: Bool = false) -> DeckWebPreviewModel {
        let pid = Self.normalizedPageID(pageID)
        let key = Self.compositeKey(threadKey: threadKey, pageID: pid)
        if let existing = pages[key] {
            if existing.ephemeral == ephemeral || !ephemeral {
                return existing
            }
            // Recreating an existing page as ephemeral replaces its data store cleanly.
            existing.cancelPendingNavigations()
            existing.webView.stopLoading()
        }
        let created = DeckWebPreviewModel(pageID: pid, threadKey: threadKey, ephemeral: ephemeral)
        pages[key] = created
        var list = pageIDsByThread[threadKey] ?? []
        if !list.contains(pid) {
            list.append(pid)
            pageIDsByThread[threadKey] = list
        }
        return created
    }

    func model(for item: DeckPreviewItem, threadKey: String) -> DeckWebPreviewModel {
        model(threadKey: threadKey, pageID: item.reuseKey)
    }

    public func stopAgentControl() {
        stoppedByUser = true
        activeAgentStep = nil
        resolvePendingDomainApproval(allow: false, remember: false)
        for model in pages.values {
            model.cancelPendingNavigations()
        }
    }

    public func resumeAgentControl() {
        stoppedByUser = false
    }

    public func resolvePendingDomainApproval(allow: Bool, remember: Bool) {
        if allow, remember, let host = pendingDomainApproval?.host.lowercased() {
            approvedExternalHosts.insert(host)
        }
        pendingDomainApproval = nil
        let waiters = approvalContinuations
        approvalContinuations.removeAll()
        for waiter in waiters {
            waiter.resume(returning: allow)
        }
    }

    private func ensureDomainAllowed(for url: URL) async -> Bool {
        guard requireExternalDomainApproval, !Self.isLocalURL(url) else { return true }
        let host = (url.host ?? "").lowercased()
        guard !host.isEmpty else { return true }
        if approvedExternalHosts.contains(host) { return true }
        pendingDomainApproval = DeckBrowserDomainApproval(host: host, url: url.absoluteString)
        return await withCheckedContinuation { continuation in
            approvalContinuations.append(continuation)
        }
    }

    public func closePage(threadKey: String, pageID: String?) -> Bool {
        let pid = Self.normalizedPageID(pageID)
        let key = Self.compositeKey(threadKey: threadKey, pageID: pid)
        guard let removed = pages.removeValue(forKey: key) else { return false }
        removed.cancelPendingNavigations()
        removed.webView.stopLoading()
        if var list = pageIDsByThread[threadKey] {
            list.removeAll { $0 == pid }
            pageIDsByThread[threadKey] = list.isEmpty ? nil : list
        }
        return true
    }

    /// Executes a JSON-encoded `fugue browser` request from `DeckOpenURLListener` and returns JSON bytes.
    public func handleCommandJSON(_ line: Data, store: DeckStore, windowShown: Bool) async -> Data {
        guard let raw = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": "unreadable request"], options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
        }
        let reply = await handleCommand(raw, store: store, windowShown: windowShown)
        return (try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])) ?? Data("{\"ok\":false}".utf8)
    }

    /// Executes a `fugue browser` request from `DeckOpenURLListener` on `@MainActor`.
    public func handleCommand(_ raw: [String: Any], store: DeckStore, windowShown: Bool) async -> [String: Any] {
        let action = (raw["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pageID = Self.normalizedPageID(raw["id"] as? String)
        let blockID = raw["block_id"] as? String

        if action == "ls" {
            let list: [[String: Any]] = pages.keys.sorted().compactMap { key in
                guard let m = pages[key] else { return nil }
                return [
                    "id": m.pageID,
                    "thread": m.threadKey,
                    "url": m.url?.absoluteString ?? "",
                    "title": m.title,
                    "loading": m.isLoading,
                    "ephemeral": m.ephemeral,
                ]
            }
            return ["ok": true, "pages": list]
        }

        if stoppedByUser {
            // The agent reads these refusals: English whatever the UI language, like the rest.
            return ["ok": false, "error": "the user stopped the agent's browser actions; wait until they allow them again in Fugue Agents"]
        }

        guard let owner = resolveOwnerThread(blockID: blockID, store: store) else {
            return ["ok": false, "error": "no conversation in Fugue Agents goes with this terminal"]
        }

        if action == "close" {
            let closed = closePage(threadKey: owner, pageID: pageID)
            if closed, store.previewsByThread[owner]?.item.reuseKey == pageID {
                store.previewsByThread.removeValue(forKey: owner)
            }
            return ["ok": true, "closed": closed, "id": pageID]
        }

        let stepLabel = Self.describeStep(action: action, raw: raw)
        activeAgentStep = stepLabel
        defer {
            if activeAgentStep == stepLabel { activeAgentStep = nil }
        }

        let wantsEphemeral = (raw["ephemeral"] as? String) == "true"
        let pageModel = model(threadKey: owner, pageID: pageID, ephemeral: wantsEphemeral)

        switch action {
        case "navigate":
            guard let urlStr = raw["url"] as? String, let url = URL(string: urlStr),
                  let scheme = url.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) else {
                return ["ok": false, "error": "invalid URL"]
            }
            let allowed = await ensureDomainAllowed(for: url)
            if !allowed || stoppedByUser {
                return ["ok": false, "error": "the user declined access to the external domain \(url.host ?? url.absoluteString)"]
            }
            _ = store.openURLFromTerminal(url, reuseKey: pageID, blockID: blockID, windowShown: windowShown || true)
            let waitMs = Int(raw["wait_ms"] as? String ?? "") ?? 10_000
            let loadErr = await pageModel.loadAndWait(url, timeoutMs: max(500, min(waitMs, 25_000)))
            if stoppedByUser {
                return ["ok": false, "error": "the user stopped the agent's browser actions"]
            }
            if let loadErr {
                return ["ok": false, "error": loadErr]
            }
            let resolvedTitle = await pageModel.resolveDocumentTitle()
            return [
                "ok": true,
                "id": pageID,
                "ephemeral": pageModel.ephemeral,
                "url": pageModel.url?.absoluteString ?? url.absoluteString,
                "title": resolvedTitle,
                "message": "Navigated to \(pageModel.url?.absoluteString ?? url.absoluteString)",
            ]

        case "back":
            guard pageModel.webView.canGoBack else {
                return ["ok": false, "error": "cannot go back (no previous page in history)"]
            }
            let err = await pageModel.navigateHistoryAndWait(forward: false, timeoutMs: 10_000)
            if let err { return ["ok": false, "error": err] }
            let title = await pageModel.resolveDocumentTitle()
            return ["ok": true, "id": pageID, "url": pageModel.url?.absoluteString ?? "", "title": title, "message": "Went back"]

        case "forward":
            guard pageModel.webView.canGoForward else {
                return ["ok": false, "error": "cannot go forward"]
            }
            let err = await pageModel.navigateHistoryAndWait(forward: true, timeoutMs: 10_000)
            if let err { return ["ok": false, "error": err] }
            let title = await pageModel.resolveDocumentTitle()
            return ["ok": true, "id": pageID, "url": pageModel.url?.absoluteString ?? "", "title": title, "message": "Went forward"]

        case "reload":
            let err = await pageModel.reloadAndWait(timeoutMs: 15_000)
            if let err { return ["ok": false, "error": err] }
            let title = await pageModel.resolveDocumentTitle()
            return ["ok": true, "id": pageID, "url": pageModel.url?.absoluteString ?? "", "title": title, "message": "Reloaded page"]

        case "snapshot":
            let interactiveOnly = (raw["interactive_only"] as? String) == "true"
            let maxElements = max(10, min(Int(raw["max_elements"] as? String ?? "") ?? 150, 500))
            do {
                let result = try await pageModel.takeDOMSnapshot(interactiveOnly: interactiveOnly, maxElements: maxElements)
                return [
                    "ok": true,
                    "id": pageID,
                    "url": pageModel.url?.absoluteString ?? "",
                    "title": await pageModel.resolveDocumentTitle(),
                    "snapshot": result.text,
                    "elements": result.elements,
                ]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "click":
            guard let target = raw["target"] as? String, !target.isEmpty else {
                return ["ok": false, "error": "missing click target"]
            }
            let forceJS = (raw["force_js"] as? String) == "true"
            do {
                let summary = try await pageModel.clickElement(target: target, forceJS: forceJS)
                return ["ok": true, "id": pageID, "message": summary]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "hover":
            guard let target = raw["target"] as? String, !target.isEmpty else {
                return ["ok": false, "error": "missing hover target"]
            }
            do {
                let summary = try await pageModel.hoverElement(target: target)
                return ["ok": true, "id": pageID, "message": summary]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "fill":
            guard let target = raw["target"] as? String, !target.isEmpty,
                  let value = raw["value"] as? String else {
                return ["ok": false, "error": "fill requires target and value"]
            }
            do {
                let summary = try await pageModel.fillElement(target: target, value: value)
                return ["ok": true, "id": pageID, "message": summary]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "select":
            guard let target = raw["target"] as? String, !target.isEmpty,
                  let value = raw["value"] as? String else {
                return ["ok": false, "error": "select requires target and value"]
            }
            do {
                let summary = try await pageModel.selectOption(target: target, value: value)
                return ["ok": true, "id": pageID, "message": summary]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "press":
            guard let key = raw["key"] as? String, !key.isEmpty else {
                return ["ok": false, "error": "press requires key"]
            }
            let target = raw["ref"] as? String
            do {
                let summary = try await pageModel.pressKey(key: key, target: target)
                return ["ok": true, "id": pageID, "message": summary]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "scroll":
            let direction = (raw["direction"] as? String) ?? "down"
            let px = Int(raw["px"] as? String ?? "")
            let target = raw["ref"] as? String
            do {
                let summary = try await pageModel.scrollPage(direction: direction, pixels: px, target: target)
                return ["ok": true, "id": pageID, "message": summary]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "wait":
            let text = raw["text"] as? String
            let selector = raw["selector"] as? String
            let networkIdle = (raw["network_idle"] as? String) == "true"
            let ms = Int(raw["ms"] as? String ?? "")
            let timeoutMs = max(200, min(Int(raw["timeout_ms"] as? String ?? "") ?? 10_000, 30_000))
            do {
                let msg = try await pageModel.waitForCondition(
                    text: text,
                    selector: selector,
                    networkIdle: networkIdle,
                    fixedMs: ms,
                    timeoutMs: timeoutMs,
                    isCancelled: { [weak self] in self?.stoppedByUser == true }
                )
                return ["ok": true, "id": pageID, "message": msg]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "screenshot":
            let outPath = raw["out"] as? String
            let fullPage = (raw["full_page"] as? String) == "true"
            do {
                let shot = try await pageModel.captureScreenshot(toPath: outPath, fullPage: fullPage)
                return [
                    "ok": true,
                    "id": pageID,
                    "path": shot.path,
                    "width": shot.width,
                    "height": shot.height,
                    "full_page": fullPage,
                ]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "eval":
            guard let script = raw["script"] as? String, !script.isEmpty else {
                return ["ok": false, "error": "eval requires script"]
            }
            do {
                let val = try await pageModel.evalJavaScript(script)
                return ["ok": true, "id": pageID, "value": val]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }

        case "console":
            let clear = (raw["clear"] as? String) == "true"
            let entries = pageModel.readConsoleEntries(clear: clear)
            return [
                "ok": true,
                "id": pageID,
                "entries": entries.map { [
                    "level": $0.level,
                    "message": $0.message,
                    "timestamp_ms": $0.timestampMs,
                ] as [String: Any] },
            ]

        case "network":
            let clear = (raw["clear"] as? String) == "true"
            let errorsOnly = (raw["errors_only"] as? String) == "true"
            let entries = pageModel.readNetworkEntries(clear: clear, errorsOnly: errorsOnly)
            return [
                "ok": true,
                "id": pageID,
                "entries": entries.map { entry -> [String: Any] in
                    var dict: [String: Any] = [
                        "method": entry.method,
                        "url": entry.url,
                        "status": entry.status,
                        "ok": entry.ok,
                        "duration_ms": entry.durationMs,
                        "kind": entry.kind,
                        "timestamp_ms": entry.timestampMs,
                    ]
                    if let err = entry.error { dict["error"] = err }
                    return dict
                },
            ]

        default:
            return ["ok": false, "error": "unknown browser action: \(action)"]
        }
    }

    private func resolveOwnerThread(blockID: String?, store: DeckStore) -> String? {
        if let blockID, let key = store.threadKey(forBlockID: blockID) {
            return key
        }
        if let active = store.activeThreadKey {
            return active
        }
        return store.previewOwnerKey
    }

    private static func describeStep(action: String, raw: [String: Any]) -> String {
        switch action {
        case "navigate": return "打开 \(raw["url"] as? String ?? "")"
        case "back": return "后退"
        case "forward": return "前进"
        case "reload": return "重新加载"
        case "snapshot": return "读取页面结构"
        case "click": return "点击 \(raw["target"] as? String ?? "")"
        case "hover": return "悬停 \(raw["target"] as? String ?? "")"
        case "fill": return "填写 \(raw["target"] as? String ?? "")"
        case "select": return "选择 \(raw["target"] as? String ?? "")"
        case "press": return "按键 \(raw["key"] as? String ?? "")"
        case "scroll": return "滚动页面 (\(raw["direction"] as? String ?? "down"))"
        case "wait": return "等待页面条件"
        case "screenshot": return (raw["full_page"] as? String) == "true" ? "截取整页截图" : "截取页面截图"
        case "eval": return "执行页面脚本"
        case "console": return "读取控制台日志"
        case "network": return "读取网络请求"
        default: return action
        }
    }

    // MARK: - JavaScript Helpers for WKWebView Automation

    /// Injected at `.atDocumentStart` in every frame: captures `console.*`, `window.onerror`,
    /// `unhandledrejection`, `window.fetch`, `XMLHttpRequest`, and `PerformanceObserver` resources,
    /// plus tracks live in-flight request count (`window.__fugueInFlight`) for `wait --network-idle`.
    static let telemetryUserScript = """
    (function() {
      if (window.__fugueTelemetryHooked) return;
      window.__fugueTelemetryHooked = true;
      window.__fugueInFlight = 0;

      function post(channel, payload) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[channel]) {
            window.webkit.messageHandlers[channel].postMessage(payload);
          }
        } catch (_) {}
      }

      function emitConsole(level, args) {
        var parts = [];
        for (var i = 0; i < args.length; i++) {
          var a = args[i];
          if (typeof a === 'string') parts.push(a);
          else {
            try { parts.push(JSON.stringify(a)); } catch (_) { parts.push(String(a)); }
          }
        }
        post('fugueConsole', { level: level, message: parts.join(' ').slice(0, 2000) });
      }
      ['log', 'info', 'warn', 'error'].forEach(function(lvl) {
        var orig = console[lvl];
        console[lvl] = function() {
          emitConsole(lvl, arguments);
          if (orig) return orig.apply(console, arguments);
        };
      });
      window.addEventListener('error', function(e) {
        emitConsole('error', [e.message || 'Uncaught error', (e.filename || '') + ':' + (e.lineno || 0)]);
      });
      window.addEventListener('unhandledrejection', function(e) {
        emitConsole('error', ['UnhandledRejection:', e.reason ? String(e.reason) : 'unknown']);
      });

      if (typeof window.fetch === 'function') {
        var origFetch = window.fetch;
        window.fetch = function(input, init) {
          var url = (typeof input === 'string') ? input : (input && input.url ? input.url : String(input));
          var method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
          var start = Date.now();
          window.__fugueInFlight = (window.__fugueInFlight || 0) + 1;
          return origFetch.apply(this, arguments).then(function(resp) {
            window.__fugueInFlight = Math.max(0, (window.__fugueInFlight || 1) - 1);
            post('fugueNetwork', {
              method: method,
              url: String(url).slice(0, 1000),
              status: resp.status || 0,
              ok: Boolean(resp.ok),
              duration_ms: Date.now() - start,
              kind: 'fetch'
            });
            return resp;
          }, function(err) {
            window.__fugueInFlight = Math.max(0, (window.__fugueInFlight || 1) - 1);
            post('fugueNetwork', {
              method: method,
              url: String(url).slice(0, 1000),
              status: 0,
              ok: false,
              duration_ms: Date.now() - start,
              kind: 'fetch',
              error: err ? String(err).slice(0, 300) : 'network error'
            });
            throw err;
          });
        };
      }

      if (typeof XMLHttpRequest === 'function') {
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function(method, url) {
          this.__fgMethod = String(method || 'GET').toUpperCase();
          this.__fgUrl = String(url || '');
          return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function() {
          var xhr = this;
          var start = Date.now();
          var settled = false;
          window.__fugueInFlight = (window.__fugueInFlight || 0) + 1;
          function finish(errMsg) {
            if (settled) return;
            settled = true;
            window.__fugueInFlight = Math.max(0, (window.__fugueInFlight || 1) - 1);
            var st = 0;
            try { st = xhr.status || 0; } catch (_) {}
            post('fugueNetwork', {
              method: xhr.__fgMethod || 'GET',
              url: (xhr.__fgUrl || '').slice(0, 1000),
              status: st,
              ok: !errMsg && st >= 200 && st < 400,
              duration_ms: Date.now() - start,
              kind: 'xhr',
              error: errMsg || ''
            });
          }
          xhr.addEventListener('loadend', function() { finish(''); });
          xhr.addEventListener('error', function() { finish('xhr error'); });
          xhr.addEventListener('abort', function() { finish('xhr aborted'); });
          return origSend.apply(this, arguments);
        };
      }

      try {
        if (typeof PerformanceObserver === 'function') {
          var po = new PerformanceObserver(function(list) {
            var entries = list.getEntries();
            for (var i = 0; i < entries.length; i++) {
              var e = entries[i];
              if (!e || e.initiatorType === 'fetch' || e.initiatorType === 'xmlhttprequest') continue;
              var st = typeof e.responseStatus === 'number' ? e.responseStatus : 200;
              post('fugueNetwork', {
                method: 'GET',
                url: String(e.name || '').slice(0, 1000),
                status: st,
                ok: st === 0 || (st >= 200 && st < 400),
                duration_ms: Math.round(e.duration || 0),
                kind: e.initiatorType || 'resource'
              });
            }
          });
          po.observe({ type: 'resource', buffered: true });
        }
      } catch (_) {}
    })();
    """

    /// Deep DOM walker that pierces open Shadow DOMs (`el.shadowRoot`) and same-origin `<iframe>`s,
    /// stores direct element references in `window.__fugueRefs` (so click/hover/fill/select/press
    /// work seamlessly inside Shadow DOM and iframes!), and extracts ARIA semantics + bounding boxes.
    static func snapshotJavaScript(interactiveOnly: Bool, maxElements: Int) -> String {
        let interactiveFlag = interactiveOnly ? "true" : "false"
        return """
        (function() {
          var interactiveOnly = \(interactiveFlag);
          var maxElements = \(maxElements);
          window.__fugueRefs = {};

          var interactiveTags = { a: 1, button: 1, input: 1, textarea: 1, select: 1, summary: 1 };
          var headingTags = { h1: 1, h2: 1, h3: 1, h4: 1, label: 1 };
          var interactiveRoles = {
            button: 1, link: 1, tab: 1, checkbox: 1, radio: 1, switch: 1,
            menuitem: 1, option: 1, combobox: 1, textbox: 1, searchbox: 1, slider: 1
          };

          var elements = [];
          var lines = [];
          var refIndex = 0;

          function isVisible(el, win) {
            try {
              var style = win.getComputedStyle(el);
              if (!style || style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') return false;
              var rect = el.getBoundingClientRect();
              return rect.width > 0 && rect.height > 0;
            } catch (_) { return false; }
          }

          function matchesTarget(el) {
            var tag = (el.tagName || '').toLowerCase();
            if (tag === 'a') return el.hasAttribute('href');
            if (interactiveTags[tag]) return true;
            var role = (el.getAttribute('role') || '').toLowerCase();
            if (interactiveRoles[role]) return true;
            if (el.getAttribute('contenteditable') === 'true') return true;
            if (!interactiveOnly && headingTags[tag]) return true;
            return false;
          }

          function labelFor(el, doc) {
            var aria = el.getAttribute('aria-label');
            if (aria) return aria;
            var labelledBy = el.getAttribute('aria-labelledby');
            if (labelledBy && doc) {
              var lbl = doc.getElementById(labelledBy.split(/\\s+/)[0]);
              if (lbl && lbl.innerText) return lbl.innerText;
            }
            if (el.id && doc) {
              try {
                var explicit = doc.querySelector('label[for="' + el.id.replace(/"/g, '\\\\"') + '"]');
                if (explicit && explicit.innerText) return explicit.innerText;
              } catch (_) {}
            }
            return el.innerText || el.getAttribute('placeholder') || el.getAttribute('title') || '';
          }

          function walk(root, doc, win, ox, oy, depth, scopeTag) {
            if (!root || elements.length >= maxElements || depth > 24) return;
            var children = root.children || [];
            for (var i = 0; i < children.length && elements.length < maxElements; i++) {
              var el = children[i];
              var tag = (el.tagName || '').toLowerCase();
              if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'template') continue;

              if (matchesTarget(el) && isVisible(el, win)) {
                refIndex++;
                var ref = 'e' + refIndex;
                try { el.setAttribute('data-fugue-ref', ref); } catch (_) {}
                window.__fugueRefs[ref] = { el: el, doc: doc, win: win, ox: ox, oy: oy };

                var role = el.getAttribute('role') || tag;
                var typeAttr = el.getAttribute('type') || '';
                var text = String(labelFor(el, doc) || '').replace(/\\s+/g, ' ').trim().slice(0, 120);
                var val = (tag === 'input' || tag === 'textarea' || tag === 'select') ? String(el.value || '').slice(0, 80) : '';
                var href = tag === 'a' ? (el.getAttribute('href') || '').slice(0, 120) : '';
                var rect = el.getBoundingClientRect();

                var states = [];
                if (el.disabled || el.getAttribute('aria-disabled') === 'true') states.push('disabled');
                if (el.checked || el.getAttribute('aria-checked') === 'true') states.push('checked');
                if (el.getAttribute('aria-expanded') === 'true') states.push('expanded');
                if (el.getAttribute('aria-selected') === 'true') states.push('selected');
                if (scopeTag) states.push(scopeTag);

                var desc = '[' + ref + '] ' + role + (typeAttr ? '[' + typeAttr + ']' : '');
                if (text) desc += ' "' + text + '"';
                if (val) desc += ' value="' + val + '"';
                if (href) desc += ' href="' + href + '"';
                if (states.length) desc += ' (' + states.join(', ') + ')';
                lines.push(desc);
                elements.push({
                  ref: ref,
                  tag: tag,
                  role: role,
                  text: text,
                  value: val,
                  href: href,
                  states: states,
                  box: {
                    x: Math.round(rect.left + ox),
                    y: Math.round(rect.top + oy),
                    w: Math.round(rect.width),
                    h: Math.round(rect.height)
                  }
                });
              }

              if (el.shadowRoot) {
                walk(el.shadowRoot, doc, win, ox, oy, depth + 1, 'shadow');
              }

              if (tag === 'iframe') {
                try {
                  var fdoc = el.contentDocument;
                  var fwin = el.contentWindow;
                  if (fdoc && fdoc.body && fwin && isVisible(el, win)) {
                    var frect = el.getBoundingClientRect();
                    walk(fdoc.body, fdoc, fwin, ox + frect.left, oy + frect.top, depth + 1, 'iframe');
                  }
                } catch (_) {}
              } else {
                walk(el, doc, win, ox, oy, depth + 1, scopeTag);
              }
            }
          }

          if (document.body) walk(document.body, document, window, 0, 0, 0, '');
          var bodyText = (document.body ? (document.body.innerText || '') : '').replace(/\\n{3,}/g, '\\n\\n').trim().slice(0, 2000);
          var header = 'Title: ' + (document.title || '') + '\\nURL: ' + (location.href || '') + '\\nElements (' + elements.length + '):';
          var out = header + '\\n' + lines.join('\\n') + (bodyText ? '\\n\\nVisible Text:\\n' + bodyText : '');
          return JSON.stringify({ text: out, elements: elements });
        })();
        """
    }

    /// Resolves an `[eN]` ref (including elements inside open Shadow DOMs or same-origin `<iframe>`s
    /// via `window.__fugueRefs`) or CSS selector across main document, open shadow roots, and same-origin iframes.
    /// Returns `{ el, doc, win, ox, oy }` or `null`.
    static func targetResolverEntryJS(_ target: String) -> String {
        let escaped = jsStringLiteral(target)
        return """
        (function(raw) {
          var clean = raw.trim();
          if (clean.startsWith('[') && clean.endsWith(']')) clean = clean.slice(1, -1);
          if (/^e\\d+$/.test(clean)) {
            var reg = window.__fugueRefs && window.__fugueRefs[clean];
            if (reg && reg.el && reg.el.isConnected) return reg;
            var direct = document.querySelector('[data-fugue-ref="' + clean + '"]');
            if (direct) return { el: direct, doc: document, win: window, ox: 0, oy: 0 };
          }
          function deepQuery(root, doc, win, ox, oy, depth) {
            if (!root || depth > 16) return null;
            try {
              var hit = root.querySelector(raw);
              if (hit) return { el: hit, doc: doc, win: win, ox: ox, oy: oy };
            } catch (_) { return null; }
            var all = root.querySelectorAll ? root.querySelectorAll('*') : [];
            for (var i = 0; i < all.length; i++) {
              var n = all[i];
              if (n.shadowRoot) {
                var sh = deepQuery(n.shadowRoot, doc, win, ox, oy, depth + 1);
                if (sh) return sh;
              }
              if ((n.tagName || '').toLowerCase() === 'iframe') {
                try {
                  if (n.contentDocument && n.contentWindow) {
                    var r = n.getBoundingClientRect();
                    var fh = deepQuery(n.contentDocument, n.contentDocument, n.contentWindow, ox + r.left, oy + r.top, depth + 1);
                    if (fh) return fh;
                  }
                } catch (_) {}
              }
            }
            return null;
          }
          return deepQuery(document, document, window, 0, 0, 0);
        })(\(escaped))
        """
    }

    static func jsStringLiteral(_ s: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
           let arr = String(data: data, encoding: .utf8),
           arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }
}

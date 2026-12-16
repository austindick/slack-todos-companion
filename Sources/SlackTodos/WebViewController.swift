import AppKit
import SlackTodosCore
import WebKit

/// Hosts Slack's web client and trims it down to the To-dos view (see companion.js).
@MainActor
final class WebViewController: NSViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private(set) var webView: CompanionWebView!
    private(set) var trimEnabled = true
    var onBackgroundColor: ((CSSColor) -> Void)?
    /// A text field in the page gained (true) or lost (false) focus.
    var onKeyboardWanted: ((Bool) -> Void)?

    private var devTimer: Timer?
    /// Throwaway web views that catch `window.open('')`-then-navigate popups.
    private var popupCatchers: [PopupCatcher] = []

    // MARK: Setup

    override func loadView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()  // persistent: sign in once
        config.applicationNameForUserAgent = Self.safariApplicationName()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        // WebKit's default: a hidden page keeps running, throttled. Its own live connection keeps
        // To-dos current, and Slack catches up when the window shows again.
        config.preferences.inactiveSchedulingPolicy = .throttle
        installUserScripts(on: config.userContentController)
        config.userContentController.add(WeakMessageHandler(self), contentWorld: .page, name: "companion")

        let webView = CompanionWebView(frame: NSRect(x: 0, y: 0, width: 420, height: 800), configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.pageZoom = Settings.pageZoom
        webView.isInspectable = true
        webView.onMouseDown = { [weak self] in self?.mouseDownInPage() }
        self.webView = webView
        view = webView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        webView.load(URLRequest(url: startURL()))
        if Settings.devMode { startDevWatcher() }
    }

    private func startURL() -> URL {
        if let path = Settings.todosPath, path.hasPrefix("/client/"),
           let url = URL(string: "https://app.slack.com" + path) {
            return url
        }
        return Routing.clientStartURL
    }

    /// Slack desktop rounds its workspace card 12pt on macOS 26 and later (6pt before); the web
    /// client in this window always uses 6pt, so companion.css overrides it to match.
    static let workspaceCornerRadius = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 12 : 6

    private func installUserScripts(on controller: WKUserContentController) {
        controller.removeAllUserScripts()
        let css = Self.resource("companion", "css") ?? ""
        let config = """
        window.__companionConfig = { trim: \(trimEnabled), dev: \(Settings.devMode), \
        cornerRadius: \(Self.workspaceCornerRadius), css: \(Self.jsStringLiteral(css)) };
        """
        controller.addUserScript(WKUserScript(
            source: config + Self.earlyScript,
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        if let js = Self.resource("companion", "js") {
            controller.addUserScript(WKUserScript(
                source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        } else {
            DebugTools.log("companion.js missing from bundle")
        }
    }

    /// Runs before Slack's own scripts: keeps the companion from ever showing notifications
    /// (Slack desktop stays your notifier), and notices to-dos changed elsewhere.
    private static let earlyScript = """
    (function () {
      if (window.top !== window) return;
      function SilentNotification() { return { close() {}, addEventListener() {}, removeEventListener() {} }; }
      SilentNotification.permission = 'denied';
      SilentNotification.maxActions = 0;
      SilentNotification.requestPermission = function (cb) {
        if (typeof cb === 'function') cb('denied');
        return Promise.resolve('denied');
      };
      try { Object.defineProperty(window, 'Notification', { value: SilentNotification, writable: true, configurable: true }); } catch (e) {}

      // Slack dims its UI and drops hover affordances when its window isn't focused. The companion
      // sits beside Slack desktop and is meant to work while Slack is the active app, so the page
      // is told it has focus whenever the window is on screen. The app turns this off when the
      // window is hidden, the screen is asleep or locked (see setPageActsFocused), so Slack's
      // focus-based idle/away logic still sees the user leave.
      var actFocused = true;
      var realHasFocus = Document.prototype.hasFocus;
      try {
        Object.defineProperty(Document.prototype, 'hasFocus', {
          configurable: true, writable: true,
          value: function () { return actFocused || realHasFocus.call(this); },
        });
      } catch (e) {}
      window.addEventListener('blur', function (ev) {
        if (actFocused && ev.target === window) ev.stopImmediatePropagation();
      }, true);
      window.__stcRealHasFocus = function () { return realHasFocus.call(document); };

      // Slack's web client doesn't reliably apply to-do changes made in another app (e.g. Slack
      // desktop): a clear leaves the row, and other edits can leave the list out of step (one to-do
      // missing, another shown twice).
      // Watch the live connection for to-do event types ("saved_…"; nothing else is read) so
      // companion.js can refresh the list.
      var NativeWebSocket = window.WebSocket;
      if (NativeWebSocket) {
        var WatchedWebSocket = function (url, protocols) {
          var ws = arguments.length > 1 ? new NativeWebSocket(url, protocols) : new NativeWebSocket(url);
          try {
            ws.addEventListener('message', function (ev) {
              var d = ev.data;
              if (typeof d !== 'string' || d.indexOf('"saved_') === -1) return;
              try {
                var type = JSON.parse(d).type;
                if (typeof type === 'string' && type.indexOf('saved_') === 0 && typeof window.__stcOnSavedChange === 'function') window.__stcOnSavedChange(type);
              } catch (e) {}
            });
          } catch (e) {}
          return ws;
        };
        WatchedWebSocket.prototype = NativeWebSocket.prototype;
        Object.setPrototypeOf(WatchedWebSocket, NativeWebSocket);
        try { window.WebSocket = WatchedWebSocket; } catch (e) {}
      }
      window.__stcSetActFocused = function (on) {
        on = !!on;
        if (on === actFocused) return;
        actFocused = on;
        if (!realHasFocus.call(document)) window.dispatchEvent(new FocusEvent(on ? 'focus' : 'blur'));
      };
    })();
    """

    // MARK: Commands

    /// ⌘R. Anywhere but Slack's client (a sign-in error page, or a page a redirect left the window
    /// on), start over at To-dos instead of reloading that page.
    func reload() {
        if let url = webView.url, Routing.isClientURL(url) {
            webView.reload()
        } else {
            webView.load(URLRequest(url: startURL()))
        }
    }

    /// Whether you can see the page (see CompanionWindowController.updatePageFocus).
    private var pageVisible: Bool {
        pageActsFocused && webView.window?.occlusionState.contains(.visible) == true
    }
    private static let minRefreshInterval: TimeInterval = 3
    private var lastRefreshAt = Date.distantPast
    private var refreshScheduled = false
    /// A to-do was changed elsewhere while the window was hidden: refresh when it shows.
    private var refreshWhenVisible = false
    /// The page's process ended while the window was hidden: reload when it shows.
    private var reloadWhenVisible = false
    private var crashTimes: [Date] = []

    /// A to-do was changed elsewhere. Reloading Slack is expensive, so only do it while you can
    /// see the window, and at most every few seconds.
    private func refreshTodos() {
        guard trimEnabled else { return }
        guard pageVisible else {
            if !refreshWhenVisible { DebugTools.log("to-do changed elsewhere; refreshing when the window shows") }
            refreshWhenVisible = true
            return
        }
        let since = Date().timeIntervalSince(lastRefreshAt)
        if since < Self.minRefreshInterval {
            guard !refreshScheduled else { return }
            refreshScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.minRefreshInterval - since) { [weak self] in
                self?.refreshScheduled = false
                self?.refreshTodos()
            }
            return
        }
        lastRefreshAt = Date()
        DebugTools.log("to-do changed elsewhere; refreshing the list")
        reloadBehindSnapshot()
    }

    private func catchUpOnceVisible() {
        if reloadWhenVisible {
            reloadWhenVisible = false
            refreshWhenVisible = false
            DebugTools.log("window visible; reloading after the page's process ended")
            webView.reload()
        } else if refreshWhenVisible {
            refreshWhenVisible = false
            refreshTodos()
        }
    }

    /// Reload without the page visibly blanking and rebuilding: cover the web view with a picture
    /// of the current list, reload underneath, and fade the picture out once To-dos is back.
    private var reloadCover: NSView?
    /// Until the reload commits, status messages still come from the old page.
    private var coverAwaitingCommit = false
    private func reloadBehindSnapshot() {
        guard reloadCover == nil, trimEnabled, webView.window?.occlusionState.contains(.visible) == true else {
            webView.reload(); return
        }
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let self else { return }
            if let image {
                let cover = SnapshotCover(frame: self.webView.bounds)
                cover.image = image
                cover.autoresizingMask = [.width, .height]
                self.webView.addSubview(cover)
                self.reloadCover = cover
                self.coverAwaitingCommit = true
                if Settings.devMode { DebugTools.log("refresh: covered with snapshot") }
                // Never leave the old picture up if the page doesn't come back as expected.
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak cover] in
                    if let cover, self?.reloadCover === cover { self?.removeReloadCover() }
                }
            }
            self.webView.reload()
        }
    }

    private func revealAfterReload() {
        guard let cover = reloadCover else { return }
        // Give Slack a moment to draw the list under the picture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            if self?.reloadCover === cover { self?.removeReloadCover() }
        }
    }

    private func removeReloadCover() {
        guard let cover = reloadCover else { return }
        reloadCover = nil
        if Settings.devMode { DebugTools.log("refresh: snapshot removed") }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            cover.animator().alphaValue = 0
        }, completionHandler: { cover.removeFromSuperview() })
    }

    /// Whether Slack's page should behave as focused while another app is active (see earlyScript).
    var pageActsFocused = true {
        didSet {
            guard pageActsFocused != oldValue else { return }
            syncPageFocus()
            if pageActsFocused { catchUpOnceVisible() }
        }
    }

    private func syncPageFocus() {
        webView.evaluateJavaScript("window.__stcSetActFocused && window.__stcSetActFocused(\(pageActsFocused))")
    }

    /// A real click in the page. Sign-in pages (Okta and other non-Slack hosts) don't report text
    /// fields, so a click there takes the keyboard for typing.
    private func mouseDownInPage() {
        guard let host = webView.url?.host, !Routing.isSlackHost(host) else { return }
        onKeyboardWanted?(true)
    }

    /// Typing paused: if no field holds unsent text, the page drops its focus and the app hands
    /// the keyboard back. Answers false while a draft is in progress.
    func releaseKeyboardIfIdle(_ completion: @escaping (Bool) -> Void) {
        webView.evaluateJavaScript(
            "window.__companion && window.__companion.releaseIfIdle ? window.__companion.releaseIfIdle() : true"
        ) { result, _ in completion((result as? Bool) ?? true) }
    }

    /// The keyboard went elsewhere; the page stops treating its field as being typed in.
    func keyboardReleased() {
        webView.evaluateJavaScript("window.__companion && window.__companion.keyboardReleased && window.__companion.keyboardReleased()")
    }

    func adjustZoom(by delta: Double) { setZoom(Double(webView.pageZoom) + delta) }

    func setZoom(_ zoom: Double) {
        let clamped = min(max((zoom * 10).rounded() / 10, 0.5), 2.0)
        webView.pageZoom = clamped
        Settings.pageZoom = clamped
    }

    /// "Show Full Slack" turns trimming off (for sign-in or Slack settings) and back on.
    func setTrimEnabled(_ enabled: Bool) {
        trimEnabled = enabled
        installUserScripts(on: webView.configuration.userContentController)  // survives reloads
        webView.evaluateJavaScript("window.__companion && window.__companion.setTrim(\(enabled))", completionHandler: nil)
        DebugTools.log("trim \(enabled ? "on" : "off")")
    }

    // MARK: Messages from companion.js

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        let fromSlack = Routing.isSlackHost(message.frameInfo.securityOrigin.host)

        switch type {
        case "openInSlack":
            guard fromSlack, let s = body["url"] as? String, let url = URL(string: s) else { return }
            let team = Routing.teamID(fromClientPath: webView.url?.path)
            if let deep = Routing.deepLink(fromSlackWebURL: url, currentTeamID: team,
                                           workspaceForOrg: Settings.workspaceForOrg, teamForHost: Settings.teamForHost) {
                SlackDesktop.open(deepLink: deep)
            } else {
                SlackDesktop.activate()
            }
        case "todosPath":
            guard fromSlack, let path = body["path"] as? String, path.hasPrefix("/client/"),
                  path.count < 200, !Routing.isConversationPath(path) else { return }
            if Settings.todosPath != path {
                Settings.todosPath = path
                DebugTools.log("learned To-dos path \(path)")
            }
        case "workspaceTeams":
            guard fromSlack, let pairs = body["pairs"] as? [[String]] else { return }
            // The page reports every org it knows ("" for an org with several workspaces), so the
            // saved map is replaced: an org that gained a workspace, or that you left, drops out.
            var map: [String: String] = [:]
            for pair in pairs where pair.count == 2 && pair[0].hasPrefix("E") && pair[0].count < 20
                && pair[1].hasPrefix("T") && pair[1].count < 20 {
                map[pair[0]] = pair[1]
            }
            if map != Settings.workspaceForOrg {
                Settings.workspaceForOrg = map
                DebugTools.log("workspace mapping \(map)")
            }
            if let hostPairs = body["hosts"] as? [[String]] {
                var hosts: [String: String] = [:]
                for pair in hostPairs where pair.count == 2 && pair[0].count < 120 && Routing.isSlackHost(pair[0])
                    && (pair[1].hasPrefix("T") || pair[1].hasPrefix("E")) && pair[1].count < 20 {
                    hosts[pair[0].lowercased()] = pair[1]
                }
                if hosts != Settings.teamForHost {
                    Settings.teamForHost = hosts
                    DebugTools.log("workspace domains \(hosts.count)")
                }
            }
        case "background":
            guard let s = body["color"] as? String, let color = CSSColor.parse(s) else { return }
            onBackgroundColor?(color)
            if color.alpha > 0.5 {
                webView.underPageBackgroundColor = NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1)
            }
        case "refreshTodos":
            guard fromSlack else { return }
            refreshTodos()
        case "keyboard":
            guard fromSlack, let wanted = body["wanted"] as? Bool else { return }
            // Only take the keyboard for a field you clicked (or while already typing here), never
            // for one Slack focused on its own: that would pull your typing out of Slack desktop.
            if wanted, !webView.hadRecentInput(within: 3),
               (webView.window as? CompanionPanel)?.isReallyKey != true { return }
            onKeyboardWanted?(wanted)
        case "status":
            let status = body["status"] as? String
            DebugTools.log("status \(status ?? "?") \(body["detail"] ?? "")")
            if reloadCover != nil, !coverAwaitingCommit {
                if status == "isolated" {
                    revealAfterReload()
                } else if status == "fallback" || status == "untrimmed" || status == "signin" {
                    removeReloadCover()  // To-dos isn't coming back as a list; don't hold the picture up
                }
            }
        case "log":
            if Settings.devMode { DebugTools.log("js: \(body["message"] ?? "")") }
        default:
            break
        }
    }

    // MARK: Navigation policy

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.allow) }

        guard let frame = navigationAction.targetFrame else {
            // New-window requests are handled in createWebViewWith.
            return decisionHandler(.allow)
        }
        if !frame.isMainFrame {
            return decisionHandler(Routing.allowsSubframe(url) ? .allow : .cancel)
        }

        let decision = Routing.classify(url, kind: Self.kind(for: navigationAction.navigationType), context: currentContext())
        switch decision {
        case .stay:
            decisionHandler(.allow)
        case .openInSlackApp(let deep):
            decisionHandler(.cancel)
            SlackDesktop.open(deepLink: deep)
        case .openInBrowser(let target), .handOffToSystem(let target):
            decisionHandler(.cancel)
            NSWorkspace.shared.open(target)
        case .cancel:
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // Downloads (files Slack can't display inline) go to the browser.
        if navigationResponse.isForMainFrame, !navigationResponse.canShowMIMEType,
           let url = navigationResponse.response.url {
            decisionHandler(.cancel)
            NSWorkspace.shared.open(url)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        coverAwaitingCommit = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let url = webView.url { DebugTools.log("loaded \(url.host ?? "")\(url.path)") }
        if !pageActsFocused { syncPageFocus() }  // each page load starts with it on
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        DebugTools.log("navigation failed: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        // -999 is a cancelled load (our own policy decisions); 102 is "frame load interrupted".
        if nsError.code != NSURLErrorCancelled && nsError.code != 102 {
            DebugTools.log("load failed: \(error.localizedDescription)")
            removeReloadCover()
        }
    }

    /// Reload after the page's process ends, but not while the window is hidden (WebKit ends
    /// hidden pages under memory pressure), and back off if it keeps ending.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        removeReloadCover()
        let now = Date()
        crashTimes = crashTimes.filter { now.timeIntervalSince($0) < 300 } + [now]
        guard pageVisible else {
            DebugTools.log("web content process terminated while hidden; reloading when visible")
            reloadWhenVisible = true
            return
        }
        let delay = crashTimes.count <= 1 ? 0 : min(pow(2, Double(crashTimes.count - 1)), 60)
        DebugTools.log("web content process terminated; reloading in \(Int(delay))s")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            if self.pageVisible { self.webView.reload() } else { self.reloadWhenVisible = true }
        }
    }

    private func currentContext() -> NavigationContext {
        let current = webView.url
        return NavigationContext(
            inClient: current.map(Routing.isClientURL) ?? false,
            currentTeamID: Routing.teamID(fromClientPath: current?.path),
            workspaceForOrg: Settings.workspaceForOrg,
            teamForHost: Settings.teamForHost)
    }

    static func kind(for type: WKNavigationType) -> NavigationKind {
        switch type {
        case .linkActivated: return .linkClick
        case .formSubmitted, .formResubmitted: return .formSubmission
        case .backForward, .reload: return .reloadOrHistory
        default: return .redirectOrScript
        }
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // A window the page opened without a click or key press (on load, from a timer) may not
        // open a browser tab or another app.
        let requested = navigationAction.navigationType == .linkActivated || self.webView.hadRecentInput(within: 2)
        let kind: NavigationKind = requested ? .newWindow : .unrequestedWindow
        guard let url = navigationAction.request.url, url.absoluteString != "about:blank", !url.absoluteString.isEmpty else {
            // `window.open('')` followed by a navigation: catch where it goes, then route it.
            let catcher = PopupCatcher(configuration: configuration) { [weak self] target, catcher in
                guard let self else { return }
                if let target { self.routeNewWindow(target, kind: kind) }
                self.popupCatchers.removeAll { $0 === catcher }
            }
            popupCatchers.append(catcher)
            return catcher.webView
        }
        routeNewWindow(url, kind: kind, request: navigationAction.request)
        return nil
    }

    private func routeNewWindow(_ url: URL, kind: NavigationKind, request: URLRequest? = nil) {
        switch Routing.classify(url, kind: kind, context: currentContext()) {
        case .stay:
            webView.load(request ?? URLRequest(url: url))
        case .openInSlackApp(let deep):
            SlackDesktop.open(deepLink: deep)
        case .openInBrowser(let target), .handOffToSystem(let target):
            NSWorkspace.shared.open(target)
        case .cancel:
            break
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        present(alert) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        present(alert) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.begin { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)  // huddles and calls belong in Slack desktop
    }

    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    // MARK: Debug snapshot

    /// Writes snapshot.png, dom-outline.txt and state.json to ~/Library/Logs/SlackTodosCompanion/.
    func captureDebugSnapshot() {
        DebugTools.ensureDirectory()
        let dir = DebugTools.directory

        webView.takeSnapshot(with: nil) { image, error in
            guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                DebugTools.log("snapshot image failed: \(error?.localizedDescription ?? "unknown")")
                return
            }
            try? png.write(to: dir.appendingPathComponent("snapshot.png"))
        }

        webView.evaluateJavaScript(
            "window.__companion ? window.__companion.domOutline() : 'companion script not loaded on ' + location.host"
        ) { result, error in
            let text = (result as? String) ?? "error: \(error?.localizedDescription ?? "unknown")"
            try? text.write(to: dir.appendingPathComponent("dom-outline.txt"), atomically: true, encoding: .utf8)
        }

        webView.evaluateJavaScript(
            "JSON.stringify(window.__companion ? window.__companion.debugState() : { loaded: false })"
        ) { [weak self] result, error in
            guard let self else { return }
            var state: [String: Any] = [:]
            if let s = result as? String, let data = s.data(using: .utf8),
               let page = try? JSONSerialization.jsonObject(with: data) {
                state["page"] = page
            } else {
                state["pageError"] = error?.localizedDescription ?? "no result"
            }
            let url = self.webView.url
            state["native"] = [
                "url": "\(url?.scheme ?? "")://\(url?.host ?? "")\(url?.path ?? "")",
                "trimEnabled": self.trimEnabled,
                "pageZoom": Double(self.webView.pageZoom),
                "keepOnTop": Settings.keepOnTop,
                "todosPath": Settings.todosPath ?? "",
                "windowFrame": NSStringFromRect(self.view.window?.frame ?? .zero),
                "devMode": Settings.devMode,
            ] as [String: Any]
            if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: dir.appendingPathComponent("state.json"))
            }
            DebugTools.log("debug snapshot written")
        }
    }

    // MARK: Dev mode (--dev): file triggers for tuning without rebuilding

    private func startDevWatcher() {
        DebugTools.ensureDirectory()
        devTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkDevTriggers() }
        }
    }

    private func checkDevTriggers() {
        let fm = FileManager.default
        let dir = DebugTools.directory

        let snapshotTrigger = dir.appendingPathComponent("request-snapshot")
        if fm.fileExists(atPath: snapshotTrigger.path) {
            try? fm.removeItem(at: snapshotTrigger)
            captureDebugSnapshot()
        }

        let reloadTrigger = dir.appendingPathComponent("request-reload")
        if fm.fileExists(atPath: reloadTrigger.path) {
            try? fm.removeItem(at: reloadTrigger)
            webView.reload()
        }

        let evalFile = dir.appendingPathComponent("eval.js")
        if fm.fileExists(atPath: evalFile.path), let source = try? String(contentsOf: evalFile, encoding: .utf8) {
            try? fm.removeItem(at: evalFile)
            webView.callAsyncJavaScript(source, arguments: [:], in: nil, in: .page) { result in
                let text: String
                switch result {
                case .success(let value): text = Self.describe(value)
                case .failure(let error): text = "error: \(error)"
                }
                try? text.write(to: dir.appendingPathComponent("eval-result.txt"), atomically: true, encoding: .utf8)
            }
        }
    }

    // MARK: Helpers

    static func describe(_ value: Any) -> String {
        if let s = value as? String { return s }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return String(describing: value)
    }

    static func resource(_ name: String, _ ext: String) -> String? {
        let url = Bundle.main.url(forResource: name, withExtension: ext)
            ?? Bundle.module.url(forResource: name, withExtension: ext)
        return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    static func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONEncoder().encode(s), let literal = String(data: data, encoding: .utf8) else { return "\"\"" }
        return literal
    }

    /// Appended to WebKit's default user agent so Slack sees a supported Safari.
    static func safariApplicationName() -> String {
        let version = Bundle(path: "/Applications/Safari.app")?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "18.0"
        return "Version/\(version) Safari/605.1.15"
    }
}

/// A still picture of the page shown during a refresh. It swallows clicks and scrolling so
/// nothing lands on the half-loaded page underneath.
final class SnapshotCover: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) { image?.draw(in: bounds) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// Avoids the retain cycle WKUserContentController creates with its message handlers.
final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// The companion's web view. It acts on the first click even while another app (Slack desktop) is
/// active, instead of spending that click on bringing the window forward.
final class CompanionWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Your last click or key press in the page: tells pop-ups and focus you asked for apart from
    /// ones the page made on its own.
    private var lastUserInput = Date.distantPast
    var onMouseDown: (() -> Void)?
    func hadRecentInput(within seconds: TimeInterval) -> Bool { Date().timeIntervalSince(lastUserInput) < seconds }

    override func mouseDown(with event: NSEvent) {
        lastUserInput = Date()
        onMouseDown?()
        super.mouseDown(with: event)
    }
    override func rightMouseDown(with event: NSEvent) {
        lastUserInput = Date()
        super.rightMouseDown(with: event)
    }
    override func keyDown(with event: NSEvent) {
        lastUserInput = Date()
        super.keyDown(with: event)
    }
    /// Clicks don't make the companion the key window, so Slack desktop's window stays key (its
    /// cursor and keyboard keep working). Text fields take the keyboard separately when focused.
    override var needsPanelToBecomeKey: Bool { false }

    // WebKit only tracks the mouse while this app is active, so hover (row highlights, the to-do
    // hover buttons, tooltips) stops while Slack desktop is in front. A second tracking area that
    // is always active feeds mouse movement to WebKit while the window isn't key.
    private lazy var inactiveHover = InactiveHoverForwarder(webView: self)
    private var inactiveTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = inactiveTrackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: inactiveHover, userInfo: nil)
        addTrackingArea(area)
        inactiveTrackingArea = area
    }
}

/// Owner of CompanionWebView's always-on tracking area. Forwards only while the window isn't key,
/// so WebKit never gets the same movement twice.
final class InactiveHoverForwarder: NSResponder {
    private weak var webView: WKWebView?

    init(webView: WKWebView) {
        self.webView = webView
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var shouldForward: Bool {
        guard let window = webView?.window else { return false }
        return !((window as? CompanionPanel)?.isReallyKey ?? window.isKeyWindow)
    }

    private var forwarded = 0
    private var lastReport = Date.distantPast

    override func mouseMoved(with event: NSEvent) {
        guard shouldForward else { return }
        webView?.mouseMoved(with: event)
        if Settings.devMode {
            forwarded += 1
            if Date().timeIntervalSince(lastReport) > 5 {
                lastReport = Date()
                DebugTools.log("hover forwarded while not key: \(forwarded)")
            }
        }
    }
    override func mouseEntered(with event: NSEvent) { if shouldForward { webView?.mouseMoved(with: event) } }
    override func mouseExited(with event: NSEvent) { if shouldForward { webView?.mouseExited(with: event) } }
}

/// An invisible web view returned for blank popups; reports the first real URL it navigates to,
/// or nil if it never navigates (so it doesn't linger).
@MainActor
final class PopupCatcher: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private let onURL: (URL?, PopupCatcher) -> Void
    private var done = false

    init(configuration: WKWebViewConfiguration, onURL: @escaping (URL?, PopupCatcher) -> Void) {
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        self.onURL = onURL
        super.init()
        webView.navigationDelegate = self
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, !self.done else { return }
            self.done = true
            self.onURL(nil, self)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.absoluteString != "about:blank" else {
            return decisionHandler(.allow)
        }
        decisionHandler(.cancel)
        guard !done else { return }
        done = true
        onURL(url, self)
    }
}

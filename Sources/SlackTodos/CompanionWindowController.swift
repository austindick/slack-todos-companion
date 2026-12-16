import AppKit
import SlackTodosCore

/// The single companion window: a slim, Slack-colored frame around the web view.
@MainActor
final class CompanionWindowController: NSWindowController, NSWindowDelegate {
    let web = WebViewController()
    /// "Update to …" at the right of the top bar, shown by the updater.
    let updateBadge = UpdateBadge()
    private static let autosaveName = "SlackTodosCompanionWindow"
    /// Height of Slack desktop's top bar, measured from a screenshot of Slack 4.53 on macOS 27.
    private static let slackTopBarHeight: CGFloat = 40

    init() {
        // A non-activating panel: clicking it never takes focus away from Slack desktop, so Slack
        // stays the active app (no dimming, no wasted click when you go back to it). The panel only
        // takes the keyboard while you type in it (see keyboardWanted).
        let window = CompanionPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        window.becomesKeyOnlyIfNeeded = true
        window.hidesOnDeactivate = false
        window.isFloatingPanel = false
        // Behave like an ordinary window for Spaces, Mission Control, tiling and ⌘`.
        window.collectionBehavior = [.managed, .participatesInCycle]
        window.title = "Slack To-dos"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Slack desktop's dark top bar: an empty compact toolbar centers the traffic lights in a
        // ~38pt title bar, and the web view starts 40pt down (Slack's exact height). Everything
        // above it shows the window's background color, which follows Slack's theme.
        let toolbar = NSToolbar(identifier: "SlackTodosToolbar")
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 320, height: 420)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // Slack's default aubergine until the page reports its real background.
        window.backgroundColor = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1)
        super.init(window: window)

        window.delegate = self
        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        let barHeight = max(Self.slackTopBarHeight, titlebarHeight.rounded(.up))
        window.contentViewController = TopBarController(content: web, height: barHeight)
        if !window.setFrameUsingName(Self.autosaveName) {
            Self.placeBesideSlack(window)
        }
        window.setFrameAutosaveName(Self.autosaveName)
        updateBadge.attach(to: window, barHeight: barHeight)
        updateBadge.setBarColor(window.backgroundColor)

        web.onBackgroundColor = { [weak self] color in self?.applyBackground(color) }
        web.onKeyboardWanted = { [weak self] wanted in self?.keyboardWanted(wanted) }
        // Tells the idle handback when the mouse leaves the window (works while Slack is active).
        mouseWatcher.onExit = { [weak self] in
            guard let self, let panel = self.window as? CompanionPanel else { return }
            self.checkIdle(panel)
        }
        window.contentView?.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: mouseWatcher, userInfo: nil))
        applyKeepOnTop()
        watchVisibility()
    }

    /// Closing the companion window quits the app.
    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    // MARK: Acting focused beside Slack

    /// The app you were in before typing here; the keyboard goes back to it when you're done.
    private var returnApp: NSRunningApplication?
    /// Whether the companion is holding the keyboard for typing (drives the idle handback).
    private var holdingKeyboard = false
    private var keyboardSince = Date.distantPast
    /// One-shot timer, re-armed on every key press: fires once typing has paused long enough.
    private var idleTimer: Timer?
    /// Typing has paused long enough; waiting for the mouse to leave the window.
    private var idleDue = false
    private var idleQueryPending = false
    private var pendingHandback: DispatchWorkItem?
    private var activationObserver: NSObjectProtocol?
    /// Bumped whenever a handback starts or is cancelled, so stale callbacks do nothing.
    private var handbackGeneration = 0
    private let mouseWatcher = MouseExitWatcher()

    /// A text field in the page gained or lost focus (or you clicked a sign-in page). Take the
    /// keyboard for typing without activating the app; when typing is done, give it back.
    private func keyboardWanted(_ wanted: Bool) {
        guard let panel = window as? CompanionPanel else { return }
        if Settings.devMode { DebugTools.log("keyboard \(wanted ? "wanted" : "done") reallyKey=\(panel.isReallyKey) companionActive=\(NSApp.isActive)") }
        pendingHandback?.cancel()
        if wanted {
            cancelActivationHandoff()
            rememberReturnApp()
            panel.takeKeyboard()
            startIdleWatch(panel)
        } else {
            // Focus often hops straight to another field ("done" then "wanted" right away), so
            // wait a beat and only hand back if typing didn't resume.
            let handback = DispatchWorkItem { [weak self, weak panel] in
                guard let self, let panel, panel.isReallyKey || NSApp.isActive else { return }
                self.giveKeyboardBack(panel)
            }
            pendingHandback = handback
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: handback)
        }
    }

    private func rememberReturnApp() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            returnApp = front
        }
    }

    /// Slack often keeps a text field focused after you submit (ready for the next to-do), so the
    /// page never says typing ended. Hand the keyboard back once typing pauses (0.3 s after Return,
    /// otherwise 2 s) and the mouse is outside the window, but only if the field is empty: a
    /// half-typed to-do (or password) keeps the keyboard until you click elsewhere.
    private func startIdleWatch(_ panel: CompanionPanel) {
        holdingKeyboard = true
        keyboardSince = Date()
        idleDue = false
        panel.onKeyDown = { [weak self, weak panel] in
            guard let self, let panel, self.holdingKeyboard else { return }
            self.idleDue = false
            self.scheduleIdleCheck(panel)
        }
        scheduleIdleCheck(panel)
    }

    private func stopIdleWatch() {
        holdingKeyboard = false
        idleDue = false
        idleTimer?.invalidate()
        idleTimer = nil
        (window as? CompanionPanel)?.onKeyDown = nil
    }

    private func scheduleIdleCheck(_ panel: CompanionPanel) {
        idleTimer?.invalidate()
        let typedSince = panel.lastKeyDown > keyboardSince
        let wait: TimeInterval = typedSince && panel.lastKeyWasReturn ? 0.3 : 2
        let due = max(panel.lastKeyDown, keyboardSince).addingTimeInterval(wait)
        let timer = Timer(fire: due, interval: 0, repeats: false) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel, self.holdingKeyboard else { return }
                self.idleDue = true
                self.checkIdle(panel)
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    /// Runs when typing has paused, and again whenever the mouse leaves the window.
    private func checkIdle(_ panel: CompanionPanel) {
        guard holdingKeyboard, idleDue, !idleQueryPending else { return }
        guard panel.isReallyKey || NSApp.isActive else { stopIdleWatch(); return }
        guard !panel.frame.contains(NSEvent.mouseLocation) else { return }  // mouseWatcher re-checks
        idleQueryPending = true
        web.releaseKeyboardIfIdle { [weak self, weak panel] idle in
            guard let self, let panel else { return }
            self.idleQueryPending = false
            guard self.holdingKeyboard, self.idleDue else { return }  // typing resumed meanwhile
            if idle {
                if Settings.devMode { DebugTools.log("keyboard idle with mouse outside; handing it back") }
                self.giveKeyboardBack(panel)
            } else {
                if Settings.devMode { DebugTools.log("keyboard idle but a draft is in progress; keeping it") }
                self.idleDue = false  // check again after the next pause in typing
            }
        }
    }

    /// The panel lost the real key status (you clicked another window, or the keyboard was
    /// handed back): stop watching, and tell the page typing is over.
    func windowDidResignKey(_ notification: Notification) {
        stopIdleWatch()
        pendingHandback?.cancel()
        web.keyboardReleased()
    }

    /// Typing in the companion takes key status away from the app you came from (and often makes
    /// the companion the active app), which stops that app's cursor changing. It needs to become the
    /// active app again (from inactive) to restore its own key window. macOS only lets an app pass
    /// activation on once it is itself active, so: become active, wait until macOS confirms it,
    /// then hand activation over. If that's refused, step aside with deactivate().
    private func giveKeyboardBack(_ panel: CompanionPanel) {
        stopIdleWatch()
        pendingHandback?.cancel()
        cancelActivationHandoff()
        let target = returnApp.flatMap { $0.isTerminated ? nil : $0 }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: Routing.slackDesktopBundleID).first
        guard let target else {
            if NSApp.isActive { NSApp.deactivate() }
            return
        }
        let generation = handbackGeneration
        if NSApp.isActive { handActivation(to: target, panel: panel, generation: generation); return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, self.handbackGeneration == generation else { return }
                self.removeActivationObserver()
                if let panel { self.handActivation(to: target, panel: panel, generation: generation) }
            }
        }
        NSApp.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.handbackGeneration == generation, self.activationObserver != nil else { return }
            self.removeActivationObserver()
            if Settings.devMode { DebugTools.log("keyboard return: companion never became active") }
        }
    }

    private func removeActivationObserver() {
        if let o = activationObserver { NotificationCenter.default.removeObserver(o) }
        activationObserver = nil
    }

    /// Typing started again: drop any handback still in flight.
    private func cancelActivationHandoff() {
        handbackGeneration += 1
        removeActivationObserver()
    }

    private func handActivation(to target: NSRunningApplication, panel: CompanionPanel, generation: Int) {
        NSApp.yieldActivation(to: target)
        let accepted = target.activate(from: .current, options: [])
        if Settings.devMode { DebugTools.log("keyboard return: activate \(target.bundleIdentifier ?? "?") accepted=\(accepted)") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak panel] in
            guard let self, self.handbackGeneration == generation else { return }
            if NSApp.isActive {
                NSApp.deactivate()
                if Settings.devMode { DebugTools.log("keyboard return: still active, deactivated") }
            }
            if Settings.devMode {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
                    DebugTools.log("keyboard returned: front=\(front) companionActive=\(NSApp.isActive) reallyKey=\(panel?.isReallyKey ?? false)")
                }
            }
        }
    }

    private var screensAsleep = false
    private var screenLocked = false
    private var sessionActive = true
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// The page acts focused (no dimming, hover works) only while you can actually see the window:
    /// not minimized or covered, the display awake and unlocked, and your login session in front.
    private func updatePageFocus() {
        guard let window else { return }
        let visible = window.occlusionState.contains(.visible)
        web.pageActsFocused = visible && !screensAsleep && !screenLocked && sessionActive
    }

    private func watchVisibility() {
        let local = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        func on(_ center: NotificationCenter, _ name: Notification.Name, _ object: Any? = nil,
                _ change: @escaping @MainActor (CompanionWindowController) -> Void) {
            let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    change(self)
                    self.updatePageFocus()
                }
            }
            observers.append((center, token))
        }
        on(local, NSWindow.didChangeOcclusionStateNotification, window) { _ in }
        on(workspace, NSWorkspace.screensDidSleepNotification) { $0.screensAsleep = true }
        on(workspace, NSWorkspace.screensDidWakeNotification) { $0.screensAsleep = false }
        on(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sessionActive = false }
        on(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionActive = true }
        on(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.screenLocked = true }
        on(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.screenLocked = false }
        updatePageFocus()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func applyKeepOnTop() {
        guard let window else { return }
        if Settings.keepOnTop {
            window.level = .floating
            // Lets it sit beside a full-screen Slack window too.
            window.collectionBehavior.insert(.fullScreenAuxiliary)
        } else {
            window.level = .normal
            window.collectionBehavior.remove(.fullScreenAuxiliary)
        }
    }

    /// Paint the top bar in Slack's theme color (the page reports it) so the window reads as Slack.
    /// The window's light/dark appearance is left to the system: the web view inherits it, and Slack's
    /// "sync with OS" mode follows it, so the companion matches the system and Slack desktop.
    private func applyBackground(_ color: CSSColor) {
        guard let window, color.alpha > 0.5 else { return }
        window.backgroundColor = NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1)
        updateBadge.setBarColor(window.backgroundColor)
    }

    /// First launch: a tall, narrow column at the right edge of the main screen.
    private static func placeBesideSlack(_ window: NSWindow) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            window.center()
            return
        }
        let visible = screen.visibleFrame
        let height = min(820, visible.height - 40)
        let frame = NSRect(
            x: visible.maxX - 420 - 20,
            y: visible.maxY - height - 20,
            width: 420,
            height: height)
        window.setFrame(frame, display: false)
    }
}

/// Lays the page out below a fixed-height top bar. The bar is just empty space over the window's
/// background (Slack's theme color) and the title bar's traffic lights, as tall as Slack desktop's.
@MainActor
final class TopBarController: NSViewController {
    private let content: NSViewController
    private let height: CGFloat

    init(content: NSViewController, height: CGFloat) {
        self.content = content
        self.height = height
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 820))
        addChild(content)
        let page = content.view
        page.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(page)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: container.topAnchor, constant: height),
            page.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view = container
    }
}

/// The companion window. A panel so it can be non-activating; it still becomes key for typing.
final class CompanionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// When you last typed in this window (drives handing the keyboard back to Slack).
    private(set) var lastKeyDown = Date.distantPast
    /// Whether that last key was Return / Enter (usually submitting, e.g. adding a to-do).
    private(set) var lastKeyWasReturn = false
    /// Called after each key press, while the controller is watching for typing to pause.
    var onKeyDown: (() -> Void)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            lastKeyDown = Date()
            lastKeyWasReturn = event.keyCode == 36 || event.keyCode == 76  // Return, keypad Enter
        }
        super.sendEvent(event)
        if event.type == .keyDown { onKeyDown?() }
    }

    /// WebKit only runs hover, cursor feedback and focus styling in a key window, and it asks the
    /// window via isKeyWindow. The panel answers yes so the page stays fully live beside Slack,
    /// while macOS's real key window (where the keyboard goes) stays Slack's. isReallyKey is the
    /// truth, for code that needs it.
    private var actsKey = true
    override var isKeyWindow: Bool { actsKey || super.isKeyWindow }
    var isReallyKey: Bool { super.isKeyWindow }

    /// Become the real key window (for typing) without activating the app.
    func takeKeyboard() {
        guard !isReallyKey else { return }
        actsKey = false  // so AppKit doesn't skip makeKey() because the window "is already key"
        makeKey()
        actsKey = true
    }
}

/// Owner of the window-wide tracking area: reports the mouse leaving, even while another app is active.
final class MouseExitWatcher: NSResponder {
    var onExit: (@MainActor () -> Void)?
    override func mouseExited(with event: NSEvent) { onExit?() }
}

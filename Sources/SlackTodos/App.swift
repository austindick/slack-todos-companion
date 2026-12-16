import AppKit
import SlackTodosCore

@main
enum SlackTodosApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

/// User-facing settings, persisted in UserDefaults.
enum Settings {
    private static let defaults = UserDefaults.standard
    private enum Key {
        static let keepOnTop = "keepOnTop"
        static let pageZoom = "pageZoom"
        static let todosPath = "todosPath"
        static let workspaceForOrg = "workspaceForOrg"
        static let teamForHost = "teamForHost"
        static let lastUpdateCheck = "lastUpdateCheck"
    }

    static var keepOnTop: Bool {
        get { defaults.bool(forKey: Key.keepOnTop) }
        set { defaults.set(newValue, forKey: Key.keepOnTop) }
    }

    static var pageZoom: Double {
        get { let z = defaults.double(forKey: Key.pageZoom); return z == 0 ? 1.0 : z }
        set { defaults.set(newValue, forKey: Key.pageZoom) }
    }

    /// The To-dos route the page script learned, e.g. `/client/T0123ABCD/todos`.
    static var todosPath: String? {
        get { defaults.string(forKey: Key.todosPath) }
        set { defaults.set(newValue, forKey: Key.todosPath) }
    }

    /// Enterprise Grid org ID (E…) → workspace ID (T…), reported by the page script.
    static var workspaceForOrg: [String: String] {
        get { defaults.dictionary(forKey: Key.workspaceForOrg) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Key.workspaceForOrg) }
    }

    /// Workspace web address (e.g. `acme.slack.com`) → its team or org ID, reported by the page
    /// script, so message links from other workspaces open in the right one.
    static var teamForHost: [String: String] {
        get { defaults.dictionary(forKey: Key.teamForHost) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Key.teamForHost) }
    }

    /// When the app last asked GitHub for a newer release.
    static var lastUpdateCheck: Date? {
        get { defaults.object(forKey: Key.lastUpdateCheck) as? Date }
        set { defaults.set(newValue, forKey: Key.lastUpdateCheck) }
    }

    /// `--dev` enables file-triggered snapshots and script eval for tuning (see README).
    static let devMode = CommandLine.arguments.contains("--dev")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var windowController: CompanionWindowController!
    private let updater = Updater()
    private var keyMonitor: Any?
    /// View, Window and Debug: the companion's own commands, whose shortcuts must beat Slack's.
    private var appCommandMenus: [NSMenu] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMainMenu()
        installShortcutPriority()
        BackgroundCursor.enable()
        windowController = CompanionWindowController()
        windowController.showWindow(nil)
        windowController.topBar.onUpdate = { [weak self] in self?.installUpdate() }
        windowController.topBar.onRefresh = { [weak self] in self?.windowController.web.reload() }
        updater.onChange = { [weak self] in
            guard let self else { return }
            self.windowController.topBar.show(self.updater.state)
        }
        updater.startAutomaticChecks()
        NSApp.activate(ignoringOtherApps: true)
        DebugTools.log("launched dev=\(Settings.devMode) version=\(updater.currentVersion)")
    }

    // Not "quit after last window closed": the companion window is a panel, which AppKit doesn't
    // count, so a passing system window (e.g. the input-method indicator while typing) closing
    // would quit the app. CompanionWindowController quits when its own window closes instead.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) { DebugTools.log("quitting") }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: Menu actions

    @objc func reloadPage(_ sender: Any?) { windowController.web.reload() }
    @objc func zoomIn(_ sender: Any?) { windowController.web.adjustZoom(by: 0.1) }
    @objc func zoomOut(_ sender: Any?) { windowController.web.adjustZoom(by: -0.1) }
    @objc func actualSize(_ sender: Any?) { windowController.web.setZoom(1.0) }
    @objc func toggleFullSlack(_ sender: Any?) { windowController.web.setTrimEnabled(!windowController.web.trimEnabled) }
    @objc func toggleKeepOnTop(_ sender: Any?) {
        Settings.keepOnTop.toggle()
        windowController.applyKeepOnTop()
    }
    @objc func openSlackApp(_ sender: Any?) { SlackDesktop.activate() }
    @objc func captureSnapshot(_ sender: Any?) { windowController.web.captureDebugSnapshot() }
    /// "Check for Updates…", or "Update to …" once one is known.
    @objc func checkForUpdates(_ sender: Any?) {
        if updater.offer != nil {
            installUpdate()
        } else {
            Task { await updater.check(userInitiated: true) }
        }
    }

    private func installUpdate() {
        guard let offer = updater.offer else { return }
        Task { await updater.install(offer) }
    }

    @objc func openLogsFolder(_ sender: Any?) {
        DebugTools.ensureDirectory()
        NSWorkspace.shared.open(DebugTools.directory)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleFullSlack(_:)):
            menuItem.state = windowController.web.trimEnabled ? .off : .on
        case #selector(toggleKeepOnTop(_:)):
            menuItem.state = Settings.keepOnTop ? .on : .off
        case #selector(checkForUpdates(_:)):
            switch updater.state {
            case .checking: menuItem.title = "Checking for Updates…"
            case .installing: menuItem.title = "Updating…"
            case let .available(offer): menuItem.title = "Update to \(offer.version)…"
            default: menuItem.title = "Check for Updates…"
            }
            return !updater.isBusy
        default:
            break
        }
        return true
    }

    /// The Slack page sees key presses before the menu bar and swallows many shortcuts (⌘⇧T is
    /// Slack's Threads, for one). Offer each key press to the companion's own command menus first;
    /// everything else (typing, Edit menu, Slack's other shortcuts) carries on to the page.
    private func installShortcutPriority() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.modifierFlags.contains(.command),
                  event.window === self.windowController?.window else { return event }
            for menu in self.appCommandMenus where menu.performKeyEquivalent(with: event) {
                return nil
            }
            return event
        }
    }

    // MARK: Menu construction

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()

        @discardableResult
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let holder = NSMenuItem()
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }

        submenu("Slack To-dos", [
            item("About Slack To-dos", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(checkForUpdates(_:))),
            .separator(),
            item("Hide Slack To-dos", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Slack To-dos", #selector(NSApplication.terminate(_:)), "q"),
        ])

        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])

        let viewMenu = submenu("View", [
            item("Reload", #selector(reloadPage(_:)), "r"),
            .separator(),
            item("Actual Size", #selector(actualSize(_:)), "0"),
            item("Zoom In", #selector(zoomIn(_:)), "="),
            item("Zoom Out", #selector(zoomOut(_:)), "-"),
            .separator(),
            item("Show Full Slack", #selector(toggleFullSlack(_:)), "f", [.command, .shift]),
            item("Keep on Top", #selector(toggleKeepOnTop(_:)), "t", [.command, .shift]),
        ])

        let windowMenu = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Open Slack", #selector(openSlackApp(_:)), "o"),
        ])

        let debugMenu = submenu("Debug", [
            item("Capture Snapshot", #selector(captureSnapshot(_:)), "d", [.command, .option]),
            item("Open Logs Folder", #selector(openLogsFolder(_:))),
        ])

        appCommandMenus = [viewMenu, windowMenu, debugMenu]
        return main
    }
}

/// Lets the companion show Slack's cursors (pointer over buttons, I-beam over text) while Slack
/// desktop is the active app. macOS normally ignores cursor changes from background apps, and the
/// companion's window never activates its app. This uses the window server's long-standing
/// "SetsCursorInBackground" connection property: private, so it's looked up at runtime, and if a
/// future macOS drops it the companion just keeps the arrow.
enum BackgroundCursor {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    static func enable() {
        guard let mainSym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID"),
              let setSym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSSetConnectionProperty") else {
            DebugTools.log("background cursor unavailable")
            return
        }
        let main = unsafeBitCast(mainSym, to: MainConnection.self)
        let set = unsafeBitCast(setSym, to: SetProperty.self)
        let cid = main()
        let err = set(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        DebugTools.log("background cursor \(err == 0 ? "on" : "failed (\(err))")")
    }
}

/// Talking to the real Slack desktop app.
enum SlackDesktop {
    static func open(deepLink: URL) {
        DebugTools.log("open in Slack: \(deepLink.absoluteString)")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(deepLink, configuration: config) { _, error in
            if let error { DebugTools.log("deep link failed: \(error.localizedDescription)") }
        }
    }

    static func activate() {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Routing.slackDesktopBundleID) else {
            NSSound.beep()
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
    }
}

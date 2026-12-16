import AppKit
import SlackTodosCore

/// Checks GitHub for a newer release and installs it in place. Never installs without a click. Only accepts this
/// repository's own release zip, holding this app (same bundle identifier) at the offered version with an intact
/// signature. Your Slack sign-in and settings live outside the app, so they carry over.
@MainActor
final class Updater {
    enum State: Equatable {
        case idle, checking, installing, upToDate
        case available(UpdateOffer)
        case failed(String)
    }

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onChange?() } }
    }
    var onChange: (() -> Void)?

    private var timer: Timer?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    var offer: UpdateOffer? {
        if case let .available(offer) = state { return offer }
        return nil
    }

    var isBusy: Bool { state == .checking || state == .installing }

    /// Checks shortly after launch and then hourly, but asks GitHub at most once a day. Builds run from the repo
    /// (not in an Applications folder) never check on their own.
    func startAutomaticChecks() {
        guard UpdateInstall.canReplace(appAt: Bundle.main.bundleURL) else { return }
        Task {
            try? await Task.sleep(for: .seconds(10))
            await checkIfDue()
        }
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkIfDue() }
        }
        timer.tolerance = 300
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func checkIfDue() async {
        guard UpdateSchedule.isDue(lastCheck: Settings.lastUpdateCheck) else { return }
        if case .available = state { return }
        await check(userInitiated: false)
    }

    func check(userInitiated: Bool) async {
        if isBusy { return }
        state = .checking
        do {
            var request = URLRequest(url: ReleaseSource.latestReleaseURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 30
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw UpdateError("GitHub answered \(status)") }
            let release = try JSONDecoder().decode(ReleaseInfo.self, from: data)
            Settings.lastUpdateCheck = Date()
            if let offer = UpdateOffer.decide(currentVersion: currentVersion, release: release) {
                state = .available(offer)
                DebugTools.log("update available: \(offer.version)")
            } else {
                state = .upToDate
            }
        } catch {
            state = .failed(Self.describe(error))
            DebugTools.log("update check failed: \(Self.describe(error))")
        }
        guard userInitiated else { return }
        switch state {
        case .upToDate:
            alert("Slack To-dos \(currentVersion) is up to date.")
        case let .available(offer):
            if alert("Slack To-dos \(offer.version) is available.", info: "You have \(currentVersion).",
                     buttons: ["Update", "Later"]) {
                await install(offer)
            }
        case let .failed(reason):
            alert("Couldn't check for updates: \(reason)")
        default:
            break
        }
    }

    func install(_ offer: UpdateOffer) async {
        guard state != .installing else { return }   // a second click while the first update downloads
        let bundleURL = Bundle.main.bundleURL
        guard UpdateInstall.canReplace(appAt: bundleURL) else {
            fail("Couldn't update: Slack To-dos can only update itself in an Applications folder you can change. "
                 + "Run the install command from the README instead.", keepOffer: offer)
            return
        }
        state = .installing
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("slack-todos-update-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            let (download, response) = try await URLSession.shared.download(from: offer.downloadURL)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw UpdateError("the download failed (\(status))") }
            let zip = work.appendingPathComponent(ReleaseSource.assetName)
            try fm.moveItem(at: download, to: zip)
            let unpacked = work.appendingPathComponent("unpacked")
            try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
            let newApp = try await UpdatePackage.unpack(
                zip: zip, into: unpacked, appName: bundleURL.lastPathComponent,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "local.slacktodos.companion",
                expectedVersion: offer.version)
            try UpdatePackage.replace(bundleURL, with: newApp, scratch: work.appendingPathComponent("previous"))
        } catch {
            fail("Couldn't update: \(Self.describe(error))", keepOffer: offer)
            return
        }
        DebugTools.log("installed \(offer.version); relaunching")
        // Relaunch from a shell that outlives this process and waits for it to exit first.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = UpdateInstall.relaunchArguments(appPath: bundleURL.path, waitingFor: getpid())
        do {
            try relaunch.run()
        } catch {
            alert("Slack To-dos \(offer.version) is installed. Quit Slack To-dos and open it again to finish.")
        }
        NSApp.terminate(nil)
    }

    /// Reports a failure, keeping the offer so the menu and the top-bar button can retry.
    private func fail(_ message: String, keepOffer offer: UpdateOffer) {
        DebugTools.log(message)
        state = .available(offer)
        alert(message)
    }

    /// Shows an alert; with buttons, returns whether the first was chosen.
    @discardableResult
    private func alert(_ message: String, info: String? = nil, buttons: [String] = []) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        if let info { alert.informativeText = info }
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func describe(_ error: Error) -> String {
        (error as? UpdateError)?.message ?? error.localizedDescription
    }
}

/// "Update to 1.2.0" in the window's top bar while an update is available. Sized like Slack's own header buttons
/// (Add to-do: 28pt tall, 12pt side padding, 13pt text), filled a shade lighter than the top bar, and pinned to the
/// top-right corner with equal top and right insets and a corner radius concentric with the window's.
@MainActor
final class UpdateBadge {
    private let button = TopBarButton()
    private weak var window: NSWindow?
    var onClick: (() -> Void)? {
        get { button.onClick }
        set { button.onClick = newValue }
    }

    init() {
        button.isHidden = true
    }

    /// Puts the button in the window's title bar, beside the traffic lights' own view, so it gets clicks there.
    func attach(to window: NSWindow, barHeight: CGFloat) {
        self.window = window
        guard let titlebar = window.standardWindowButton(.closeButton)?.superview else { return }
        let geometry = TopBarButtonGeometry(windowCornerRadius: Self.cornerRadius(of: window), barHeight: barHeight,
                                            buttonHeight: TopBarButton.height)
        button.cornerRadius = geometry.cornerRadius
        button.inset = geometry.inset
        button.autoresizingMask = [.minXMargin, .minYMargin]   // stays pinned to the top-right corner
        titlebar.addSubview(button)
        layout()
    }

    func setBarColor(_ color: NSColor) { button.barColor = color }

    func show(_ state: Updater.State) {
        switch state {
        case let .available(offer):
            button.title = "Update to \(offer.version)"
            button.isEnabled = true
            button.isHidden = false
        case .installing:
            button.title = "Updating…"
            button.isEnabled = false
            button.isHidden = false
        default:
            button.isHidden = true
        }
        layout()
        if !button.isHidden { logPlacement() }
    }

    private func layout() {
        guard let titlebar = button.superview else { return }
        let size = button.intrinsicContentSize
        button.frame = NSRect(x: titlebar.bounds.maxX - button.inset - size.width,
                              y: titlebar.bounds.maxY - button.inset - size.height,
                              width: size.width, height: size.height)
    }

    /// The window's own corner radius: macOS's value when it shares it, otherwise its usual one for this OS.
    private static func cornerRadius(of window: NSWindow) -> CGFloat {
        let key = "_cornerRadius"
        if window.responds(to: NSSelectorFromString(key)), let value = window.value(forKey: key) as? NSNumber,
           value.doubleValue > 0, value.doubleValue < 60 {
            return CGFloat(value.doubleValue)
        }
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 16 : 10
    }

    /// Where the button landed, in window coordinates, for the log (checks it sits in the top bar, on screen).
    private func logPlacement() {
        guard let window, let content = window.contentView?.superview else {
            DebugTools.log("update button: not in a window")
            return
        }
        let frame = button.convert(button.bounds, to: nil)
        let bounds = content.bounds
        DebugTools.log("update button \"\(button.title)\" top=\(Int(bounds.height - frame.maxY)) right=\(Int(bounds.width - frame.maxX)) "
                       + "w=\(Int(frame.width)) h=\(Int(frame.height)) radius=\(Int(button.cornerRadius)) "
                       + "in \(Int(bounds.width))×\(Int(bounds.height)) enabled=\(button.isEnabled)")
    }
}

/// A button drawn like Slack's small header buttons, in the top bar's color family.
@MainActor
final class TopBarButton: NSView {
    static let height: CGFloat = 28
    private static let padding: CGFloat = 12
    private static let font = NSFont.systemFont(ofSize: 13, weight: .regular)

    var onClick: (() -> Void)?
    var inset: CGFloat = 6
    var cornerRadius: CGFloat = 10 { didSet { layer?.cornerRadius = cornerRadius } }
    var barColor: NSColor = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1) { didSet { restyle() } }
    var title = "" {
        didSet {
            label.stringValue = title
            setAccessibilityLabel(title)
            invalidateIntrinsicContentSize()
        }
    }
    var isEnabled = true {
        didSet {
            setAccessibilityEnabled(isEnabled)
            window?.invalidateCursorRects(for: self)
            restyle()
        }
    }

    private let label = NSTextField(labelWithString: "")
    private var hovering = false { didSet { restyle() } }
    private var pressing = false { didSet { restyle() } }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: Self.height))
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        label.font = Self.font
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -0.5),   // Slack's 1px bottom padding
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: Self.font]).width)
        return NSSize(width: textWidth + Self.padding * 2, height: Self.height)
    }

    /// Clicks land even though the companion's panel never activates its app.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        if isEnabled { NSCursor.pointingHand.set() }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressing = true
    }

    override func mouseUp(with event: NSEvent) {
        guard pressing else { return }
        pressing = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick?()
        return true
    }

    /// A shade lighter than the bar (darker on a light bar), lighter still on hover; text and outline to match.
    private func restyle() {
        let bar = barColor.usingColorSpace(.sRGB) ?? barColor
        let luminance = 0.2126 * bar.redComponent + 0.7152 * bar.greenComponent + 0.0722 * bar.blueComponent
        let dark = luminance < 0.5
        let toward: NSColor = dark ? .white : .black
        let amount: CGFloat = !isEnabled ? 0.08 : pressing ? 0.07 : hovering ? 0.16 : 0.11
        let fill = bar.blended(withFraction: amount, of: toward) ?? bar
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = (dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.16)).cgColor
        let text = dark ? NSColor(srgbRed: 0.91, green: 0.91, blue: 0.91, alpha: 1)
                        : NSColor(srgbRed: 0.114, green: 0.11, blue: 0.114, alpha: 1)
        label.textColor = isEnabled ? text : text.withAlphaComponent(0.55)
    }
}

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

import Foundation

/// A release version, "1.2.3" or "v1.2.3": three numbers, compared numerically. Anything else isn't a version.
public struct Version: Comparable, Sendable, CustomStringConvertible {
    let parts: [Int]

    public init?(_ string: String) {
        let trimmed = string.hasPrefix("v") ? String(string.dropFirst()) : string
        let pieces = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = pieces.compactMap { Int($0) }
        guard pieces.count == 3, numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        parts = numbers
    }

    public static func < (lhs: Version, rhs: Version) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }

    public var description: String { parts.map(String.init).joined(separator: ".") }
}

/// The parts of GitHub's "latest release" answer the updater uses.
public struct ReleaseInfo: Decodable, Sendable {
    public let tagName: String
    public let assets: [Asset]

    public struct Asset: Decodable, Sendable {
        public let name: String
        public let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case assets
    }
}

/// Where releases come from.
public enum ReleaseSource {
    public static let repository = "austindick/slack-todos-companion"
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    public static let assetName = "Slack-To-dos.zip"

    /// Releases are signed ad hoc, which proves a download is intact but not who made it. So the updater only
    /// downloads from this repository's own release files on github.com, over HTTPS.
    public static func isTrustedDownload(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "github.com" && url.user == nil && url.port == nil
            && url.path.hasPrefix("/\(repository)/releases/download/") && !url.path.contains("/../")
    }
}

/// A newer release the app can install.
public struct UpdateOffer: Equatable, Sendable {
    public let version: String
    public let downloadURL: URL

    /// An offer only for a release that is newer than `currentVersion` and carries the app's zip from this
    /// repository's releases.
    public static func decide(currentVersion: String, release: ReleaseInfo, assetName: String = ReleaseSource.assetName) -> UpdateOffer? {
        guard let latest = Version(release.tagName), let current = Version(currentVersion), latest > current,
              let asset = release.assets.first(where: { $0.name == assetName }),
              ReleaseSource.isTrustedDownload(asset.browserDownloadURL) else { return nil }
        return UpdateOffer(version: latest.description, downloadURL: asset.browserDownloadURL)
    }
}

/// When the app asks GitHub on its own: at most once a day.
public enum UpdateSchedule {
    public static let interval: TimeInterval = 24 * 3600

    public static func isDue(lastCheck: Date?, now: Date = Date()) -> Bool {
        guard let lastCheck else { return true }
        let elapsed = now.timeIntervalSince(lastCheck)
        return elapsed >= interval || elapsed < 0   // a clock set back counts as due
    }
}

public enum UpdateInstall {
    /// Whether an update may replace the app at `bundleURL`: it must be an .app installed in an Applications folder
    /// (~/Applications or /Applications) that we can write to. A build run from the repo, a copy macOS is running from
    /// a temporary location, or a read-only folder is left alone.
    public static func canReplace(appAt bundleURL: URL, fileManager: FileManager = .default) -> Bool {
        let folder = bundleURL.deletingLastPathComponent()
        guard bundleURL.pathExtension == "app", folder.lastPathComponent == "Applications",
              fileManager.fileExists(atPath: bundleURL.path) else { return false }
        return fileManager.isWritableFile(atPath: folder.path)
    }

    /// `/bin/sh` arguments that wait for process `pid` (the app being replaced) to exit, then run `opener` on
    /// `appPath`. Opening while the old copy is still running would only bring the old copy forward.
    public static func relaunchArguments(appPath: String, waitingFor pid: pid_t, opener: String = "/usr/bin/open") -> [String] {
        ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.1; done; exec "$2" "$0""#, appPath, String(pid), opener]
    }
}

/// Where a button sits in the window's top bar so its corners are concentric with the window's: vertically centred,
/// the same distance from the top and right edges, with the window's radius less that distance.
public struct TopBarButtonGeometry: Equatable {
    public let inset: CGFloat
    public let cornerRadius: CGFloat

    public init(windowCornerRadius: CGFloat, barHeight: CGFloat, buttonHeight: CGFloat) {
        inset = max(0, (barHeight - buttonHeight) / 2)
        cornerRadius = max(0, windowCornerRadius - inset)
    }
}

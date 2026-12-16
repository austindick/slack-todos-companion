import Foundation
import Security

public struct UpdateError: Error, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Unpacking, checking and swapping in a downloaded release. Kept apart from the app so tests can run it on real
/// zips and bundles in a temp folder.
public enum UpdatePackage {
    /// Unzips `zip` (a release's Slack-To-dos.zip) into `folder` and returns the app inside, once `verify` accepts it.
    public static func unpack(zip: URL, into folder: URL, appName: String, bundleIdentifier: String,
                              expectedVersion: String) async throws -> URL {
        try await run("/usr/bin/ditto", ["-x", "-k", zip.path, folder.path])
        let app = folder.appendingPathComponent(appName)
        guard FileManager.default.fileExists(atPath: app.path) else {
            throw UpdateError("the download didn't contain \(appName)")
        }
        try verify(app: app, bundleIdentifier: bundleIdentifier, expectedVersion: expectedVersion)
        return app
    }

    /// The new app must be intact (a valid signature over every file, both architectures), be this app (same
    /// bundle identifier, in its signature and its Info.plist) and be the version that was offered.
    public static func verify(app: URL, bundleIdentifier: String, expectedVersion: String) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("identifier \"\(bundleIdentifier)\"" as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw UpdateError("couldn't read the new version's signature")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        guard status == errSecSuccess else { throw UpdateError("the new version's signature isn't valid (\(status))") }

        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        guard info["CFBundleIdentifier"] as? String == bundleIdentifier else {
            throw UpdateError("the download is a different app")
        }
        guard let version = info["CFBundleShortVersionString"] as? String,
              Version(version) != nil, Version(version) == Version(expectedVersion) else {
            throw UpdateError("the download isn't version \(expectedVersion)")
        }
    }

    /// Moves the installed app into `scratch` and the new one into its place, putting the old one back if that fails.
    /// The caller deletes `scratch` afterwards. (Not the Trash: an old copy there could be opened by mistake.)
    public static func replace(_ installed: URL, with newApp: URL, scratch: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let old = scratch.appendingPathComponent("previous-\(installed.lastPathComponent)")
        try fm.moveItem(at: installed, to: old)
        do {
            try fm.moveItem(at: newApp, to: installed)
        } catch {
            try? fm.moveItem(at: old, to: installed)
            throw error
        }
    }

    static func run(_ tool: String, _ arguments: [String]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                if finished.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: UpdateError("\(URL(fileURLWithPath: tool).lastPathComponent) failed (\(finished.terminationStatus))"))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

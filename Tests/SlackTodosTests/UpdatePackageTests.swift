import Foundation
import XCTest
@testable import SlackTodosCore

/// Runs the updater's unpack → verify → replace steps on real, ad-hoc-signed bundles in a temp folder.
final class UpdatePackageTests: XCTestCase {
    private let id = "local.slacktodos.companion"
    private let appName = "Slack To-dos.app"
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("st-pkg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func shell(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateError("\(tool) \(args) failed") }
    }

    /// A minimal app bundle, signed ad hoc like a release.
    private func makeApp(in folder: URL, identifier: String? = nil, version: String = "1.1.0") throws -> URL {
        let app = folder.appendingPathComponent(appName)
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appendingPathComponent("SlackTodos"))
        let plist: [String: Any] = ["CFBundleIdentifier": identifier ?? id, "CFBundleExecutable": "SlackTodos",
                                    "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try shell("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", app.path])
        return app
    }

    private func zip(_ app: URL) throws -> URL {
        let zip = root.appendingPathComponent("release-\(UUID().uuidString).zip")
        try shell("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
        return zip
    }

    private func unpack(_ zip: URL, version: String = "1.1.0") async throws -> URL {
        let folder = root.appendingPathComponent("unpacked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await UpdatePackage.unpack(zip: zip, into: folder, appName: appName, bundleIdentifier: id,
                                              expectedVersion: version)
    }

    private func assertRejected(_ zip: URL, version: String = "1.1.0", _ message: String,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await unpack(zip, version: version)
            XCTFail("accepted: \(message)", file: file, line: line)
        } catch {}
    }

    func testAcceptsAnIntactReleaseOfThisApp() async throws {
        let built = root.appendingPathComponent("built")
        let app = try await unpack(try zip(try makeApp(in: built)))
        XCTAssertEqual(app.lastPathComponent, appName)
    }

    func testRejectsADifferentApp() async throws {
        let built = root.appendingPathComponent("built")
        await assertRejected(try zip(try makeApp(in: built, identifier: "com.example.other")), "other identifier")
    }

    func testRejectsTheWrongVersion() async throws {
        let built = root.appendingPathComponent("built")
        await assertRejected(try zip(try makeApp(in: built, version: "1.0.9")), "older version than offered")
    }

    func testRejectsATamperedBundle() async throws {
        let built = root.appendingPathComponent("built")
        let app = try makeApp(in: built)
        try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/Resources-extra.txt"))
        let plist = app.appendingPathComponent("Contents/Info.plist")
        var info = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any])
        info["Injected"] = "yes"
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist)
        await assertRejected(try zip(app), "modified after signing")
    }

    func testRejectsAZipWithoutTheApp() async throws {
        let other = root.appendingPathComponent("Other.app")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        await assertRejected(try zip(other), "no Slack To-dos.app inside")
    }

    func testReplacesTheInstalledApp() throws {
        let apps = root.appendingPathComponent("Applications")
        let installed = try makeApp(in: apps, version: "1.0.0")
        let new = try makeApp(in: root.appendingPathComponent("new"), version: "1.1.0")
        let scratch = root.appendingPathComponent("scratch")
        try UpdatePackage.replace(installed, with: new, scratch: scratch)
        let info = NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist"))
        XCTAssertEqual(info?["CFBundleShortVersionString"] as? String, "1.1.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: new.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.appendingPathComponent("previous-\(appName)").path))
    }

    func testPutsTheOldAppBackIfTheNewOneCantMove() throws {
        let apps = root.appendingPathComponent("Applications")
        let installed = try makeApp(in: apps, version: "1.0.0")
        let missing = root.appendingPathComponent("nowhere/\(appName)")
        XCTAssertThrowsError(try UpdatePackage.replace(installed, with: missing, scratch: root.appendingPathComponent("scratch")))
        let info = NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist"))
        XCTAssertEqual(info?["CFBundleShortVersionString"] as? String, "1.0.0")
    }

    /// The published 1.0.0 release passes the same checks an update would run. Skipped when offline.
    func testThePublishedReleasePassesTheChecks() async throws {
        let url = URL(string: "https://github.com/austindick/slack-todos-companion/releases/download/v1.0.0/Slack-To-dos.zip")!
        XCTAssertTrue(ReleaseSource.isTrustedDownload(url))
        let download: URL
        do {
            let (file, response) = try await URLSession.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw XCTSkip("release download unavailable") }
            download = file
        } catch let skip as XCTSkip {
            throw skip
        } catch {
            throw XCTSkip("offline: \(error.localizedDescription)")
        }
        let zip = root.appendingPathComponent("Slack-To-dos.zip")
        try FileManager.default.moveItem(at: download, to: zip)
        let app = try await unpack(zip, version: "1.0.0")
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/MacOS/SlackTodos").path))
    }
}

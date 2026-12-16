import Foundation
import XCTest
@testable import SlackTodosCore

final class ReleaseTests: XCTestCase {
    private func release(tag: String, assets: [String] = ["Slack-To-dos.zip"],
                         base: String = "https://github.com/austindick/slack-todos-companion/releases/download") throws -> ReleaseInfo {
        let assetJSON = assets.map { #"{"name":"\#($0)","browser_download_url":"\#(base)/\#(tag)/\#($0)"}"# }
        let json = #"{"tag_name":"\#(tag)","name":"Slack To-dos","assets":[\#(assetJSON.joined(separator: ","))]}"#
        return try JSONDecoder().decode(ReleaseInfo.self, from: Data(json.utf8))
    }

    func testParsesVersionsWithOrWithoutV() {
        XCTAssertEqual(Version("v1.2.0"), Version("1.2.0"))
        XCTAssertNotNil(Version("1.2.0"))
    }

    func testComparesNumericallyNotLexically() {
        XCTAssertGreaterThan(Version("1.0.10")!, Version("1.0.9")!)
        XCTAssertGreaterThan(Version("2.0.0")!, Version("1.9.9")!)
    }

    func testIgnoresUnparseableTags() throws {
        XCTAssertNil(Version("latest"))
        XCTAssertNil(Version("1.2"))
        XCTAssertNil(Version("1.2.3-beta"))
        XCTAssertNil(UpdateOffer.decide(currentVersion: "1.0.0", release: try release(tag: "latest")))
    }

    func testDecodesGitHubRelease() throws {
        let r = try release(tag: "v1.0.1")
        XCTAssertEqual(r.tagName, "v1.0.1")
        XCTAssertEqual(r.assets.map(\.name), ["Slack-To-dos.zip"])
        XCTAssertEqual(r.assets.first?.browserDownloadURL.absoluteString,
                       "https://github.com/austindick/slack-todos-companion/releases/download/v1.0.1/Slack-To-dos.zip")
    }

    func testOffersANewerReleaseWithTheZip() throws {
        let offer = UpdateOffer.decide(currentVersion: "1.0.0", release: try release(tag: "v1.0.1"))
        XCTAssertEqual(offer?.version, "1.0.1")
        XCTAssertEqual(offer?.downloadURL.lastPathComponent, "Slack-To-dos.zip")
    }

    func testNoOfferForTheSameOrAnOlderVersion() throws {
        XCTAssertNil(UpdateOffer.decide(currentVersion: "1.0.1", release: try release(tag: "v1.0.1")))
        XCTAssertNil(UpdateOffer.decide(currentVersion: "1.1.0", release: try release(tag: "v1.0.1")))
    }

    func testNoOfferWithoutTheZipAsset() throws {
        XCTAssertNil(UpdateOffer.decide(currentVersion: "1.0.0", release: try release(tag: "v1.0.1", assets: ["notes.txt"])))
    }

    /// Ad-hoc signing can't prove who built a download, so only this repository's own release files are accepted.
    func testOnlyDownloadsFromThisRepositorysReleases() throws {
        for base in ["https://evil.example/austindick/slack-todos-companion/releases/download",
                     "http://github.com/austindick/slack-todos-companion/releases/download",
                     "https://github.com/someone/slack-todos-companion/releases/download",
                     "https://github.com/austindick/slack-todos-companion/raw/main",
                     "https://github.com:8443/austindick/slack-todos-companion/releases/download",
                     "https://github.com/austindick/slack-todos-companion/releases/download/../../../someone/x/releases/download"] {
            XCTAssertNil(UpdateOffer.decide(currentVersion: "1.0.0", release: try release(tag: "v1.0.1", base: base)), base)
        }
    }

    func testChecksAtMostOnceADay() {
        let now = Date()
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: nil, now: now))
        XCTAssertFalse(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(-25 * 3600), now: now))
        XCTAssertTrue(UpdateSchedule.isDue(lastCheck: now.addingTimeInterval(3600), now: now))   // clock went back
    }

    /// The update button's corners are concentric with the window's: equal top and right insets, radius less inset.
    func testTopBarButtonIsConcentricWithTheWindowCorner() {
        let g = TopBarButtonGeometry(windowCornerRadius: 16, barHeight: 40, buttonHeight: 28)
        XCTAssertEqual(g.inset, 6)
        XCTAssertEqual(g.cornerRadius, 10)
        XCTAssertEqual(TopBarButtonGeometry(windowCornerRadius: 4, barHeight: 40, buttonHeight: 28).cornerRadius, 0)
        XCTAssertEqual(TopBarButtonGeometry(windowCornerRadius: 16, barHeight: 20, buttonHeight: 28).inset, 0)
    }

    func testRefusesToReplaceOutsideAWritableApplicationsFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("st-upd-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Applications")
        let app = folder.appendingPathComponent("Slack To-dos.app")
        let built = root.appendingPathComponent("build/Slack To-dos.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: built, withIntermediateDirectories: true)
        defer {
            chmod(folder.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        XCTAssertTrue(UpdateInstall.canReplace(appAt: app))
        XCTAssertFalse(UpdateInstall.canReplace(appAt: built))                                   // a build from the repo
        XCTAssertFalse(UpdateInstall.canReplace(appAt: folder))                                  // not an .app
        XCTAssertFalse(UpdateInstall.canReplace(appAt: folder.appendingPathComponent("Y.app")))  // missing
        chmod(folder.path, 0o555)
        XCTAssertFalse(UpdateInstall.canReplace(appAt: app))                                     // read-only folder
    }

    /// Relaunching must wait for the old process to exit; `open` on a still-running app just activates it.
    func testRelaunchWaitsForTheOldProcessToExit() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("st-relaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let oldApp = Process()
        oldApp.executableURL = URL(fileURLWithPath: "/bin/sleep")
        oldApp.arguments = ["0.5"]
        try oldApp.run()
        let started = Date()
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = UpdateInstall.relaunchArguments(appPath: marker.path, waitingFor: oldApp.processIdentifier,
                                                             opener: "/usr/bin/touch")
        try relaunch.run()
        relaunch.waitUntilExit()
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }
}

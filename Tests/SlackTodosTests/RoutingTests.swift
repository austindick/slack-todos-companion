import XCTest
@testable import SlackTodosCore

final class DeepLinkTests: XCTestCase {
    func url(_ s: String) -> URL { URL(string: s)! }

    func testClientConversationURL() {
        let deep = Routing.deepLink(fromSlackWebURL: url("https://app.slack.com/client/T0123ABCD/C04XYZ1234"), currentTeamID: nil)
        XCTAssertEqual(deep?.absoluteString, "slack://channel?team=T0123ABCD&id=C04XYZ1234")
    }

    func testClientThreadURL() {
        let deep = Routing.deepLink(
            fromSlackWebURL: url("https://app.slack.com/client/T0123ABCD/C04XYZ1234/thread/C04XYZ1234-1712345678.123456"),
            currentTeamID: nil)
        XCTAssertEqual(deep?.absoluteString,
                       "slack://channel?team=T0123ABCD&id=C04XYZ1234&message=1712345678.123456&thread_ts=1712345678.123456")
    }

    func testDMClientURL() {
        let deep = Routing.deepLink(fromSlackWebURL: url("https://app.slack.com/client/T0123ABCD/D0555AAAAA"), currentTeamID: nil)
        XCTAssertEqual(deep?.absoluteString, "slack://channel?team=T0123ABCD&id=D0555AAAAA")
    }

    func testArchivesPermalinkUsesItsWorkspacesTeam() {
        let hosts = ["acme.slack.com": "T0123ABCD", "other.slack.com": "T0999ZZZZ"]
        let deep = Routing.deepLink(fromSlackWebURL: url("https://acme.slack.com/archives/C04XYZ1234/p1712345678123456"),
                                    currentTeamID: "T0999ZZZZ", teamForHost: hosts)
        XCTAssertEqual(deep?.absoluteString, "slack://channel?team=T0123ABCD&id=C04XYZ1234&message=1712345678.123456")
    }

    /// A link from a workspace the companion doesn't know must not be forced into the current one.
    func testArchivesPermalinkFromUnknownWorkspaceHasNoTeam() {
        let deep = Routing.deepLink(fromSlackWebURL: url("https://elsewhere.slack.com/archives/C04XYZ1234/p1712345678123456"),
                                    currentTeamID: "T0123ABCD", teamForHost: ["acme.slack.com": "T0123ABCD"])
        XCTAssertEqual(deep?.absoluteString, "slack://channel?id=C04XYZ1234&message=1712345678.123456")
    }

    func testOrgPermalinkMapsThroughOrgToWorkspace() {
        let deep = Routing.deepLink(fromSlackWebURL: url("https://acme.enterprise.slack.com/archives/C04XYZ1234/p1712345678123456"),
                                    currentTeamID: "E0999ZZZZ", workspaceForOrg: ["E0123ABCD": "T0123ABCD"],
                                    teamForHost: ["acme.enterprise.slack.com": "E0123ABCD"])
        XCTAssertEqual(deep?.absoluteString, "slack://channel?team=T0123ABCD&id=C04XYZ1234&message=1712345678.123456")
    }

    func testArchivesThreadReplyPermalink() {
        let deep = Routing.deepLink(
            fromSlackWebURL: url("https://app.slack.com/archives/C04XYZ1234/p1712345699000001?thread_ts=1712345678.123456&cid=C04XYZ1234"),
            currentTeamID: "T0123ABCD")
        XCTAssertEqual(deep?.absoluteString,
                       "slack://channel?team=T0123ABCD&id=C04XYZ1234&message=1712345699.000001&thread_ts=1712345678.123456")
    }

    func testArchivesWithoutKnownTeam() {
        let deep = Routing.deepLink(fromSlackWebURL: url("https://acme.slack.com/archives/C04XYZ1234"), currentTeamID: nil)
        XCTAssertEqual(deep?.absoluteString, "slack://channel?id=C04XYZ1234")
    }

    func testNonConversationURLsHaveNoDeepLink() {
        XCTAssertNil(Routing.deepLink(fromSlackWebURL: url("https://app.slack.com/client/T0123ABCD/todos"), currentTeamID: nil))
        XCTAssertNil(Routing.deepLink(fromSlackWebURL: url("https://app.slack.com/client/T0123ABCD"), currentTeamID: nil))
        XCTAssertNil(Routing.deepLink(fromSlackWebURL: url("https://example.com/archives/C04XYZ1234"), currentTeamID: nil))
    }

    func testEnterpriseOrgIDIsMappedToWorkspace() {
        let map = ["E0ACMEORG1": "T0ACMEWS1"]
        let client = Routing.deepLink(fromSlackWebURL: url("https://app.slack.com/client/E0ACMEORG1/C0ACME123"),
                                      currentTeamID: nil, workspaceForOrg: map)
        XCTAssertEqual(client?.absoluteString, "slack://channel?team=T0ACMEWS1&id=C0ACME123")
        let permalink = Routing.deepLink(fromSlackWebURL: url("https://acme-hq.slack.com/archives/C0ACME123/p1712345678123456"),
                                         currentTeamID: "E0ACMEORG1", workspaceForOrg: map,
                                         teamForHost: ["acme-hq.slack.com": "T0ACMEWS1"])
        XCTAssertEqual(permalink?.absoluteString, "slack://channel?team=T0ACMEWS1&id=C0ACME123&message=1712345678.123456")
        // Without a mapping the org ID passes through unchanged.
        let unmapped = Routing.deepLink(fromSlackWebURL: url("https://app.slack.com/client/E0ACMEORG1/C0ACME123"), currentTeamID: nil)
        XCTAssertEqual(unmapped?.absoluteString, "slack://channel?team=E0ACMEORG1&id=C0ACME123")
    }

    /// The URL companion.js builds when a message to-do is clicked.
    func testClickedToDoLinkTargetsMessageInWorkspace() {
        let map = ["E0ACMEORG1": "T0ACMEWS1"]
        let message = Routing.deepLink(fromSlackWebURL: url("https://app.slack.com/archives/C0ACME123/p1712345678123456"),
                                       currentTeamID: "E0ACMEORG1", workspaceForOrg: map)
        XCTAssertEqual(message?.absoluteString, "slack://channel?team=T0ACMEWS1&id=C0ACME123&message=1712345678.123456")
        let reply = Routing.deepLink(
            fromSlackWebURL: url("https://app.slack.com/archives/D0ACME123/p1712345699000001?thread_ts=1712345678.123456&cid=D0ACME123"),
            currentTeamID: "E0ACMEORG1", workspaceForOrg: map)
        XCTAssertEqual(reply?.absoluteString,
                       "slack://channel?team=T0ACMEWS1&id=D0ACME123&message=1712345699.000001&thread_ts=1712345678.123456")
    }

    func testMessageTSParsing() {
        XCTAssertEqual(Routing.messageTS(fromPermalinkComponent: "p1712345678123456"), "1712345678.123456")
        XCTAssertNil(Routing.messageTS(fromPermalinkComponent: "x1712345678123456"))
        XCTAssertNil(Routing.messageTS(fromPermalinkComponent: "p123"))
    }

    func testPathHelpers() {
        XCTAssertEqual(Routing.teamID(fromClientPath: "/client/T0123ABCD/C04XYZ1234"), "T0123ABCD")
        XCTAssertEqual(Routing.teamID(fromClientPath: "/client/E0123ABCD/todos"), "E0123ABCD")
        XCTAssertNil(Routing.teamID(fromClientPath: "/signin"))
        XCTAssertNil(Routing.teamID(fromClientPath: nil))
        XCTAssertTrue(Routing.isConversationPath("/client/T0123ABCD/C04XYZ1234"))
        XCTAssertTrue(Routing.isConversationPath("/client/T0123ABCD/G04XYZ1234/thread/x"))
        XCTAssertFalse(Routing.isConversationPath("/client/T0123ABCD/todos"))
        XCTAssertFalse(Routing.isConversationPath("/client/T0123ABCD"))
    }
}

final class ClassifyTests: XCTestCase {
    func url(_ s: String) -> URL { URL(string: s)! }
    let inClient = NavigationContext(inClient: true, currentTeamID: "T0123ABCD", teamForHost: ["acme.slack.com": "T0123ABCD"])
    let signingIn = NavigationContext(inClient: false, currentTeamID: nil)

    func testSlackSchemeIsAlwaysCancelled() {
        XCTAssertEqual(Routing.classify(url("slack://open?team=T1"), kind: .redirectOrScript, context: signingIn), .cancel)
        XCTAssertEqual(Routing.classify(url("slack://channel?id=C1"), kind: .linkClick, context: inClient), .cancel)
    }

    func testSSORedirectChainsStay() {
        XCTAssertEqual(Routing.classify(url("https://acme.okta.com/app/slack/sso/saml"), kind: .redirectOrScript, context: signingIn), .stay)
        XCTAssertEqual(Routing.classify(url("https://login.acme.com/oauth2/authorize"), kind: .redirectOrScript, context: signingIn), .stay)
        XCTAssertEqual(Routing.classify(url("https://acme.okta.com/login/step-up"), kind: .formSubmission, context: signingIn), .stay)
        XCTAssertEqual(Routing.classify(url("https://acme.slack.com/sso/saml/start"), kind: .linkClick, context: signingIn), .stay)
    }

    func testLinksDuringSignInStayInside() {
        XCTAssertEqual(Routing.classify(url("https://login.acme.com/help"), kind: .linkClick, context: signingIn), .stay)
        XCTAssertEqual(Routing.classify(url("https://acme.okta.com/signin"), kind: .newWindow, context: signingIn), .stay)
    }

    func testExternalLinksInClientOpenInBrowser() {
        let ext = url("https://www.figma.com/file/abc")
        XCTAssertEqual(Routing.classify(ext, kind: .linkClick, context: inClient), .openInBrowser(ext))
        XCTAssertEqual(Routing.classify(ext, kind: .newWindow, context: inClient), .openInBrowser(ext))
        let help = url("https://slack.com/help/articles/1")
        XCTAssertEqual(Routing.classify(help, kind: .newWindow, context: inClient), .openInBrowser(help))
    }

    func testReauthInClientStays() {
        XCTAssertEqual(Routing.classify(url("https://acme.okta.com/app/slack"), kind: .newWindow, context: inClient), .stay)
        XCTAssertEqual(Routing.classify(url("https://acme.slack.com/signin"), kind: .linkClick, context: inClient), .stay)
    }

    func testConversationLinksOpenInSlackApp() {
        XCTAssertEqual(
            Routing.classify(url("https://app.slack.com/client/T0123ABCD/C04XYZ1234"), kind: .newWindow, context: inClient),
            .openInSlackApp(url("slack://channel?team=T0123ABCD&id=C04XYZ1234")))
        XCTAssertEqual(
            Routing.classify(url("https://acme.slack.com/archives/C04XYZ1234/p1712345678123456"), kind: .redirectOrScript, context: inClient),
            .openInSlackApp(url("slack://channel?team=T0123ABCD&id=C04XYZ1234&message=1712345678.123456")))
    }

    func testPostSignInRedirectToLastChannelStays() {
        // After SSO, Slack redirects to the last-open channel; the companion stays and switches to To-dos itself.
        XCTAssertEqual(Routing.classify(url("https://app.slack.com/client/T0123ABCD/C04XYZ1234"), kind: .redirectOrScript, context: signingIn), .stay)
    }

    func testClientNavigationsStay() {
        XCTAssertEqual(Routing.classify(url("https://app.slack.com/client/T0123ABCD/todos"), kind: .linkClick, context: inClient), .stay)
        XCTAssertEqual(Routing.classify(url("https://app.slack.com/client"), kind: .reloadOrHistory, context: inClient), .stay)
    }

    func testCustomSchemes() {
        let mail = url("mailto:someone@example.com")
        XCTAssertEqual(Routing.classify(mail, kind: .linkClick, context: inClient), .handOffToSystem(mail))
        let okta = url("com-okta-authenticator:/deviceChallenge?challengeRequest=x")
        XCTAssertEqual(Routing.classify(okta, kind: .redirectOrScript, context: signingIn), .handOffToSystem(okta))
        XCTAssertEqual(Routing.classify(url("zoommtg://zoom.us/join?confno=1"), kind: .redirectOrScript, context: inClient), .cancel)
        let zoom = url("zoommtg://zoom.us/join?confno=1")
        XCTAssertEqual(Routing.classify(zoom, kind: .linkClick, context: inClient), .handOffToSystem(zoom))
    }

    func testDangerousOrUnknownSchemesNeverHandOff() {
        for s in ["file:///Applications/Calculator.app", "x-custom://do-something", "vnc://host"] {
            XCTAssertEqual(Routing.classify(url(s), kind: .linkClick, context: inClient), .cancel, s)
            XCTAssertEqual(Routing.classify(url(s), kind: .newWindow, context: inClient), .cancel, s)
        }
    }

    func testUnrequestedWindowsOpenNoAppsOrTabs() {
        let mail = url("mailto:someone@example.com")
        XCTAssertEqual(Routing.classify(mail, kind: .unrequestedWindow, context: inClient), .cancel)
        XCTAssertEqual(Routing.classify(url("https://www.figma.com/file/abc"), kind: .unrequestedWindow, context: inClient), .cancel)
        XCTAssertEqual(Routing.classify(url("https://acme.slack.com/archives/C04XYZ1234"), kind: .unrequestedWindow, context: inClient), .cancel)
        // Sign-in pop-ups still load in the window.
        XCTAssertEqual(Routing.classify(url("https://acme.okta.com/app/slack"), kind: .unrequestedWindow, context: inClient), .stay)
        XCTAssertEqual(Routing.classify(url("https://login.acme.com/oauth2"), kind: .unrequestedWindow, context: signingIn), .stay)
        let okta = url("com-okta-authenticator:/deviceChallenge?challengeRequest=x")
        XCTAssertEqual(Routing.classify(okta, kind: .unrequestedWindow, context: signingIn), .handOffToSystem(okta))
    }

    func testPassiveSchemes() {
        XCTAssertEqual(Routing.classify(url("about:blank"), kind: .redirectOrScript, context: inClient), .stay)
    }

    func testSubframes() {
        XCTAssertTrue(Routing.allowsSubframe(url("https://app.slack.com/frame")))
        XCTAssertTrue(Routing.allowsSubframe(url("about:blank")))
        XCTAssertFalse(Routing.allowsSubframe(url("slack://open")))
    }

    func testHostMatching() {
        XCTAssertTrue(Routing.isSlackHost("acme.slack.com"))
        XCTAssertTrue(Routing.isSlackHost("app.slack.com"))
        XCTAssertFalse(Routing.isSlackHost("notslack.com"))
        XCTAssertFalse(Routing.isSlackHost("slack.com.evil.io"))
        XCTAssertTrue(Routing.isOktaHost("acme.okta.com"))
    }
}

final class CSSColorTests: XCTestCase {
    func testRGB() {
        XCTAssertEqual(CSSColor.parse("rgb(26, 29, 33)"), CSSColor(red: 26 / 255, green: 29 / 255, blue: 33 / 255))
        XCTAssertEqual(CSSColor.parse("rgba(255, 255, 255, 0.5)")?.alpha, 0.5)
        XCTAssertEqual(CSSColor.parse("rgb(0 0 0 / 50%)")?.alpha, 0.5)
        XCTAssertEqual(CSSColor.parse("#fff"), CSSColor(red: 1, green: 1, blue: 1))
        XCTAssertNil(CSSColor.parse("transparent"))
        XCTAssertNil(CSSColor.parse("rgb(1, 2)"))
    }

    func testDarkness() {
        XCTAssertTrue(CSSColor.parse("rgb(26, 29, 33)")!.isDark)
        XCTAssertFalse(CSSColor.parse("rgb(255, 255, 255)")!.isDark)
        XCTAssertTrue(CSSColor.parse("#4a154b")!.isDark)
    }
}

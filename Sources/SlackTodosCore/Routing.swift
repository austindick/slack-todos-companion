import Foundation

/// How a navigation started, simplified from `WKNavigationType` so it can be unit tested.
public enum NavigationKind: Equatable {
    /// The user clicked a link.
    case linkClick
    /// The page asked for a new window (`target=_blank`, `window.open`) right after a click or key press.
    case newWindow
    /// The page opened a window on its own (on load, from a timer): no browser tabs, no apps.
    case unrequestedWindow
    /// A form was submitted (e.g. the Okta login form).
    case formSubmission
    /// A server redirect or script-driven navigation (SSO redirect chains, `location.assign`).
    case redirectOrScript
    /// Reload or back/forward.
    case reloadOrHistory
}

/// What the companion should do with a main-frame navigation.
public enum NavigationDecision: Equatable {
    /// Load it in the companion's web view.
    case stay
    /// Hand a `slack://` deep link to the Slack desktop app.
    case openInSlackApp(URL)
    /// Open in the user's default browser.
    case openInBrowser(URL)
    /// Let macOS open a custom scheme (mailto:, okta-verify:, …).
    case handOffToSystem(URL)
    /// Drop it.
    case cancel
}

public struct NavigationContext: Equatable {
    /// True once the web view is showing the Slack client (app.slack.com/client/…), false during sign-in.
    public var inClient: Bool
    /// The workspace/team ID from the current client URL, used to build deep links for permalinks.
    public var currentTeamID: String?
    /// Enterprise Grid org ID → workspace ID, for deep links (see `Routing.deepLink`).
    public var workspaceForOrg: [String: String]
    /// Workspace web address (`acme.slack.com`) → team or org ID (see `Routing.deepLink`).
    public var teamForHost: [String: String]

    public init(inClient: Bool, currentTeamID: String?, workspaceForOrg: [String: String] = [:],
                teamForHost: [String: String] = [:]) {
        self.inClient = inClient
        self.currentTeamID = currentTeamID
        self.workspaceForOrg = workspaceForOrg
        self.teamForHost = teamForHost
    }
}

public enum Routing {
    public static let slackDesktopBundleID = "com.tinyspeck.slackmacgap"
    public static let clientStartURL = URL(string: "https://app.slack.com/client")!

    static let slackHostSuffixes = ["slack.com", "slack-edge.com", "slackb.com", "slack-gov.com"]
    static let oktaHostSuffixes = ["okta.com", "oktapreview.com", "okta-emea.com", "okta-gov.com", "oktacdn.com"]
    static let passiveSchemes: Set<String> = ["about", "data", "blob"]
    /// Schemes Okta Verify / FastPass use; allowed even from script-driven navigations.
    static let oktaSchemes: Set<String> = ["com-okta-authenticator", "okta-verify", "oktaverify"]
    /// Other schemes a clicked link may hand to macOS (mail, calls, meetings). Anything else,
    /// `file:` included, is dropped.
    static let handOffSchemes: Set<String> = [
        "mailto", "tel", "sms", "facetime", "facetime-audio",
        "zoommtg", "zoomus", "msteams", "webex", "webexteams",
    ]
    /// Slack paths that are part of signing in and must stay inside the companion.
    static let signInPathPrefixes = ["/signin", "/sso", "/ssb", "/checkcookie", "/get-started", "/workspace-signin", "/signout"]

    // MARK: Hosts

    public static func hostMatches(_ host: String, suffixes: [String]) -> Bool {
        let h = host.lowercased()
        return suffixes.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    public static func isSlackHost(_ host: String) -> Bool { hostMatches(host, suffixes: slackHostSuffixes) }
    public static func isOktaHost(_ host: String) -> Bool { hostMatches(host, suffixes: oktaHostSuffixes) }

    /// `https://app.slack.com/client/…`
    public static func isClientURL(_ url: URL) -> Bool {
        url.host?.lowercased() == "app.slack.com" && url.path.hasPrefix("/client")
    }

    static func isSignInPath(_ path: String) -> Bool {
        signInPathPrefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    // MARK: Slack IDs and paths

    /// Slack IDs look like `T0123ABCD`, `C04XYZ…`: an uppercase type letter followed by uppercase letters/digits.
    static func isSlackID(_ s: String, types: String) -> Bool {
        guard s.count >= 7, let first = s.first, types.contains(first) else { return false }
        return s.allSatisfy { ($0.isASCII && $0.isUppercase) || ($0.isASCII && $0.isNumber) }
    }

    /// `/client/T0123ABCD/…` → `T0123ABCD` (also accepts Enterprise Grid `E…` IDs).
    public static func teamID(fromClientPath path: String?) -> String? {
        guard let path else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "client", isSlackID(parts[1], types: "TE") else { return nil }
        return parts[1]
    }

    /// `/client/<team>/<C|D|G conversation>…`: a channel, DM or group DM is open.
    public static func isConversationPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count >= 3 && parts[0] == "client"
            && isSlackID(parts[1], types: "TE") && isSlackID(parts[2], types: "CDG")
    }

    /// `p1712345678123456` → `1712345678.123456`
    static func messageTS(fromPermalinkComponent component: String) -> String? {
        guard component.hasPrefix("p") else { return nil }
        let digits = component.dropFirst()
        guard digits.count > 6, digits.allSatisfy(\.isNumber) else { return nil }
        let split = digits.index(digits.endIndex, offsetBy: -6)
        return "\(digits[..<split]).\(digits[split...])"
    }

    // MARK: Deep links

    /// Converts a Slack web URL for a conversation or message into a `slack://channel?…` deep link
    /// that the Slack desktop app opens.
    ///
    /// Handles `https://app.slack.com/client/T…/C…[/thread/C…-<ts>]` and
    /// `https://<workspace>.slack.com/archives/C…[/p<ts>][?thread_ts=…]`.
    /// - Parameter currentTeamID: the companion's workspace; used for `app.slack.com/archives` links.
    /// - Parameter workspaceForOrg: Enterprise Grid org ID (`E…`) → workspace ID (`T…`). Client URLs on
    ///   Grid carry the org ID, but Slack desktop deep links want the workspace.
    /// - Parameter teamForHost: workspace web address → team/org ID. A permalink on a workspace's own
    ///   address names that workspace; one from an unknown address gets no team (Slack desktop
    ///   finds the conversation) rather than the wrong one.
    public static func deepLink(fromSlackWebURL url: URL, currentTeamID: String?,
                                workspaceForOrg: [String: String] = [:],
                                teamForHost: [String: String] = [:]) -> URL? {
        guard var link = rawDeepLink(fromSlackWebURL: url, currentTeamID: currentTeamID, teamForHost: teamForHost)
        else { return nil }
        if var comps = URLComponents(url: link, resolvingAgainstBaseURL: false),
           let i = comps.queryItems?.firstIndex(where: { $0.name == "team" }),
           let team = comps.queryItems?[i].value, let workspace = workspaceForOrg[team] {
            comps.queryItems?[i].value = workspace
            link = comps.url ?? link
        }
        return link
    }

    static func rawDeepLink(fromSlackWebURL url: URL, currentTeamID: String?,
                            teamForHost: [String: String] = [:]) -> URL? {
        guard let host = url.host?.lowercased(), isSlackHost(host) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)

        var team: String?
        var channel: String?
        var message: String?
        var threadTS: String?

        if parts.count >= 3, parts[0] == "client",
           isSlackID(parts[1], types: "TE"), isSlackID(parts[2], types: "CDG") {
            team = parts[1]
            channel = parts[2]
            if parts.count >= 5, parts[3] == "thread", let dash = parts[4].lastIndex(of: "-") {
                let ts = String(parts[4][parts[4].index(after: dash)...])
                threadTS = ts
                message = ts
            } else if parts.count >= 4, let ts = messageTS(fromPermalinkComponent: parts[3]) {
                message = ts
            }
        } else if let i = parts.firstIndex(of: "archives"), parts.count > i + 1,
                  isSlackID(parts[i + 1], types: "CDG") {
            channel = parts[i + 1]
            team = host == "app.slack.com" ? currentTeamID : teamForHost[host]
            if parts.count > i + 2 { message = messageTS(fromPermalinkComponent: parts[i + 2]) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            if let t = query?.first(where: { $0.name == "thread_ts" })?.value, !t.isEmpty { threadTS = t }
        } else {
            return nil
        }

        guard let channel else { return nil }
        var comps = URLComponents()
        comps.scheme = "slack"
        comps.host = "channel"
        var items: [URLQueryItem] = []
        if let team { items.append(URLQueryItem(name: "team", value: team)) }
        items.append(URLQueryItem(name: "id", value: channel))
        if let message { items.append(URLQueryItem(name: "message", value: message)) }
        if let threadTS { items.append(URLQueryItem(name: "thread_ts", value: threadTS)) }
        comps.queryItems = items
        return comps.url
    }

    // MARK: Navigation policy

    /// Decides what to do with a main-frame navigation (or a new-window request).
    public static func classify(_ url: URL, kind: NavigationKind, context: NavigationContext) -> NavigationDecision {
        let scheme = (url.scheme ?? "").lowercased()
        if passiveSchemes.contains(scheme) { return .stay }
        // Slack's "launching the desktop app…" redirects: the companion opens Slack itself when needed.
        if scheme == "slack" { return .cancel }
        if scheme != "http" && scheme != "https" {
            if oktaSchemes.contains(scheme) { return .handOffToSystem(url) }
            if kind == .linkClick || kind == .newWindow, handOffSchemes.contains(scheme) {
                return .handOffToSystem(url)
            }
            return .cancel
        }

        let host = url.host?.lowercased() ?? ""
        let path = url.path

        // Message permalinks belong to the real Slack app (unless the page opened them on its own).
        if kind != .unrequestedWindow, isSlackHost(host), path.split(separator: "/").contains("archives"),
           let deep = deepLink(fromSlackWebURL: url, currentTeamID: context.currentTeamID,
                               workspaceForOrg: context.workspaceForOrg, teamForHost: context.teamForHost) {
            return .openInSlackApp(deep)
        }

        switch kind {
        case .unrequestedWindow:
            // Sign-in pop-ups load here; in the client only Slack and sign-in pages may.
            if !context.inClient || isClientURL(url) { return .stay }
            if isOktaHost(host) || (isSlackHost(host) && isSignInPath(path)) { return .stay }
            return .cancel
        case .linkClick, .newWindow:
            if isClientURL(url), isConversationPath(path),
               let deep = deepLink(fromSlackWebURL: url, currentTeamID: context.currentTeamID,
                                   workspaceForOrg: context.workspaceForOrg, teamForHost: context.teamForHost) {
                return .openInSlackApp(deep)
            }
            // While signing in, keep every web link inside the companion so SSO completes here.
            if !context.inClient { return .stay }
            if isClientURL(url) { return .stay }
            if isOktaHost(host) || (isSlackHost(host) && isSignInPath(path)) { return .stay }
            return .openInBrowser(url)
        case .formSubmission, .redirectOrScript, .reloadOrHistory:
            // Server/page-driven: SSO redirect chains (including custom Okta domains) and Slack's own reloads.
            return .stay
        }
    }

    /// Sub-frames (iframes) may load web content but never trigger app launches.
    public static func allowsSubframe(_ url: URL) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()
        return scheme == "http" || scheme == "https" || passiveSchemes.contains(scheme)
    }
}

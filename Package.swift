// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SlackTodos",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure logic (URL routing, deep links, colors) — unit tested.
        .target(name: "SlackTodosCore"),
        // The app: AppKit window + WKWebView.
        .executableTarget(
            name: "SlackTodos",
            dependencies: ["SlackTodosCore"],
            resources: [
                .copy("Resources/companion.js"),
                .copy("Resources/companion.css"),
            ]
        ),
        .testTarget(name: "SlackTodosTests", dependencies: ["SlackTodosCore"]),
    ]
)

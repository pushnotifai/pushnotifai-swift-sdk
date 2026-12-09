// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PushNotifAI",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "PushNotifAI", targets: ["PushNotifAI"]),
        // Core is a product, not just an internal target, because an adopter's
        // Notification Service Extension imports it directly for
        // `NotificationTelemetry` - and because build systems that consume this
        // package expose *products* only (Bazel via rules_swift_package_manager
        // gives per-target labels package-private visibility). Productising it
        // does not widen what an extension can link: Core is extension-safe by
        // construction, and the app-side `PushNotifAI` product stays separate.
        .library(name: "PushNotifAICore", targets: ["PushNotifAICore"]),
        .library(name: "PushNotifAINSE", targets: ["PushNotifAINSE"]),
    ],
    targets: [
        // Extension-safe core: everything both the app and the Notification
        // Service Extension need. Must never gain a dependency on
        // extension-unsafe API (UIApplication et al.) — that is the whole
        // reason it is a separate target.
        .target(
            name: "PushNotifAICore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PushNotifAI",
            dependencies: ["PushNotifAICore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Links into the customer's NSE target, so it depends only on Core.
        .target(
            name: "PushNotifAINSE",
            dependencies: ["PushNotifAICore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PushNotifAITests",
            dependencies: ["PushNotifAI", "PushNotifAINSE"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)

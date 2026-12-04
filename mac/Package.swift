// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "TabletHost",
    platforms: [.macOS(.v14)],
    targets: [
        // Objective-C declarations for the private CGVirtualDisplay API (resolved at link time from CoreGraphics).
        .target(name: "CVirtualDisplay", path: "Sources/CVirtualDisplay"),
        .executableTarget(
            name: "TabletHost",
            dependencies: ["CVirtualDisplay"],
            path: "Sources/TabletHost",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)

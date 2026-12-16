// swift-tools-version: 6.2

import PackageDescription

/// The experimental AetherEngine playback engine (#389). Its own package because
/// the engine ships binary frameworks, and `Features` and `JellyfinKit` may never
/// declare a `binaryTarget` (docs/ARCHITECTURE.md § Binary dependency policy). It
/// conforms to `Features`' `PlayerEngine`; the app target is the only place the
/// two meet.
let package = Package(
    name: "AetherEnginePlayback",
    defaultLocalization: "en",
    platforms: [
        .tvOS(.v26),
        // A string for the same reason as in Features: the app's visionOS
        // deployment target is 26.2.
        .visionOS("26.2"),
    ],
    products: [
        .library(
            name: "AetherEnginePlayback",
            targets: ["AetherEnginePlayback"],
        ),
    ],
    dependencies: [
        .package(path: "../Features"),
        .package(path: "../JellyfinKit"),
        // Exact: 7.78.0 is the first release with the fixes for AE#1141 and
        // AE#1142, and each upgrade is a device-verified step.
        .package(url: "https://github.com/superuser404notfound/AetherEngine", exact: "7.78.0"),
    ],
    targets: [
        .target(
            name: "AetherEnginePlayback",
            dependencies: [
                "Features",
                "JellyfinKit",
                .product(name: "AetherEngine", package: "AetherEngine"),
            ],
            resources: [
                .process("Localizable.xcstrings"),
                // The engine's and its dependencies' licence texts, shipped in
                // the app beside the frameworks they cover, as LGPL requires.
                .copy("Licenses"),
            ],
        ),
        // Runs on the simulator, through the "Jelly Shark" scheme: the
        // engine's binaries are arm64 tvOS and visionOS only, so there is
        // no host to run it on.
        .testTarget(
            name: "AetherEnginePlaybackTests",
            dependencies: ["AetherEnginePlayback"],
        ),
    ],
)

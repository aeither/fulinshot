// swift-tools-version: 6.2
// Built with SwiftPM + scripts/build.sh (no Xcode project needed).
import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v5),
    .enableUpcomingFeature("MemberImportVisibility"),
    // "Approachable concurrency" (what Xcode's SWIFT_APPROACHABLE_CONCURRENCY enables)
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("InferSendableFromCaptures"),
    .enableUpcomingFeature("DisableOutwardActorInference"),
    .enableUpcomingFeature("GlobalActorIsolatedTypesUsability"),
]

let appSettings = swiftSettings + [.defaultIsolation(MainActor.self)]

let package = Package(
    name: "FulinShot",
    platforms: [.macOS("12.3")],
    dependencies: [
        .package(url: "https://github.com/ainame/Swift-WebP.git", exact: "0.5.0"),
    ],
    targets: [
        .target(
            name: "OCRShared",
            swiftSettings: swiftSettings
        ),
        .executableTarget(
            name: "FulinShot",
            dependencies: [
                "OCRShared",
                .product(name: "WebP", package: "Swift-WebP"),
            ],
            swiftSettings: appSettings
        ),
        .executableTarget(
            name: "OCRService",
            dependencies: ["OCRShared"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "FulinShotTests",
            dependencies: ["FulinShot"],
            swiftSettings: appSettings
        ),
    ]
)

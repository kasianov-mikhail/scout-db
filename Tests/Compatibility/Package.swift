// swift-tools-version: 6.0

import PackageDescription

// The compatibility step stages this package two levels below the checkout.
let package = Package(
    name: "Compatibility",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "Current", path: "../..")],
    targets: [
        .target(name: "LegacyDB", path: "Sources/ScoutDB"),
        .target(name: "LegacyTesting", dependencies: ["LegacyDB"], path: "Sources/ScoutDBTesting"),
        .testTarget(
            name: "CompatibilityTests",
            dependencies: [
                "LegacyDB",
                "LegacyTesting",
                .product(name: "ScoutDB", package: "Current"),
                .product(name: "ScoutDBTesting", package: "Current"),
            ],
            path: "Tests"
        ),
    ]
)

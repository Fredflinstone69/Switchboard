// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Switchboard",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "SwitchboardCore", targets: ["SwitchboardCore"]),
        .library(name: "SwitchboardAdapters", targets: ["SwitchboardAdapters"]),
        .library(name: "SwitchboardVault", targets: ["SwitchboardVault"]),
        .library(name: "SwitchboardRouter", targets: ["SwitchboardRouter"]),
        .library(name: "SwitchboardUI", targets: ["SwitchboardUI"]),
        .executable(name: "SwitchboardApp", targets: ["SwitchboardApp"]),
        .executable(name: "SwitchboardHelper", targets: ["SwitchboardHelper"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
    ],
    targets: [
        // MARK: - Core (Owned by architect)
        .target(
            name: "SwitchboardCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),

        // MARK: - Adapters (Owned by adapters worker)
        .target(
            name: "SwitchboardAdapters",
            dependencies: [
                "SwitchboardCore",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),

        // MARK: - Model Vault (Owned by vault worker)
        .target(
            name: "SwitchboardVault",
            dependencies: [
                "SwitchboardCore",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),

        // MARK: - Smart Router, Memory Governor & Fit Advisor (Owned by router worker)
        .target(
            name: "SwitchboardRouter",
            dependencies: [
                "SwitchboardCore",
                .product(name: "Hummingbird", package: "hummingbird"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),

        // MARK: - SwiftUI Views & ViewModels (Owned by ui worker)
        .target(
            name: "SwitchboardUI",
            dependencies: [
                "SwitchboardCore",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),

        // MARK: - Main macOS App Executable (Owned by ui worker)
        .executableTarget(
            name: "SwitchboardApp",
            dependencies: [
                "SwitchboardCore",
                "SwitchboardUI",
                "SwitchboardAdapters",
                "SwitchboardVault",
                "SwitchboardRouter",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),

        // MARK: - Background Helper / XPC Daemon Executable
        .executableTarget(
            name: "SwitchboardHelper",
            dependencies: [
                "SwitchboardCore",
                "SwitchboardAdapters",
                "SwitchboardVault",
                "SwitchboardRouter",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),

        // MARK: - Unit Test Targets
        .testTarget(
            name: "SwitchboardCoreTests",
            dependencies: ["SwitchboardCore"]
        ),
        .testTarget(
            name: "SwitchboardAdaptersTests",
            dependencies: ["SwitchboardAdapters", "SwitchboardCore"]
        ),
        .testTarget(
            name: "SwitchboardVaultTests",
            dependencies: ["SwitchboardVault", "SwitchboardCore"]
        ),
        .testTarget(
            name: "SwitchboardRouterTests",
            dependencies: [
                "SwitchboardRouter",
                "SwitchboardCore",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ]
        ),
        .testTarget(
            name: "SwitchboardUITests",
            dependencies: ["SwitchboardUI", "SwitchboardCore"]
        ),
    ]
)

// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "OpenDMS",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "OpenDMSCore", targets: ["OpenDMSCore"]),
        .library(name: "OpenDMSPlatform", targets: ["OpenDMSPlatform"]),
        .library(name: "OpenDMSSamples", targets: ["OpenDMSSamples"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
    ],
    targets: [
        .target(name: "OpenDMSCore"),
        .target(
            name: "OpenDMSPlatform",
            dependencies: [
                "OpenDMSCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .target(
            name: "OpenDMSSamples",
            dependencies: ["OpenDMSCore"],
            resources: [.process("Resources/samples.json")]
        ),
        .executableTarget(
            name: "opendms-crashtest",
            dependencies: [
                "OpenDMSCore", "OpenDMSPlatform",
                // Only for the verifier, which reads the database without the code under test.
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(name: "OpenDMSCoreTests", dependencies: ["OpenDMSCore", "OpenDMSSamples"]),
        .testTarget(name: "OpenDMSPlatformTests", dependencies: ["OpenDMSCore", "OpenDMSPlatform", "OpenDMSSamples"]),
        .testTarget(name: "CrashTestTests", dependencies: ["OpenDMSCore", "OpenDMSPlatform", "opendms-crashtest"]),
    ],
    swiftLanguageModes: [.v6]
)

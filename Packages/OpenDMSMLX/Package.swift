// swift-tools-version: 6.4
import PackageDescription

// Kept apart from the OpenDMS package because MLX compiles Metal shaders and
// needs xcodebuild. See docs/development.md.
let package = Package(
    name: "OpenDMSMLX",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "OpenDMSMLX", targets: ["OpenDMSMLX"]),
        .executable(name: "opendms-eval", targets: ["opendms-eval"]),
    ],
    dependencies: [
        .package(path: "../OpenDMS"),
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.1"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.33.0"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
    ],
    targets: [
        .target(
            name: "OpenDMSMLX",
            dependencies: [
                .product(name: "OpenDMSCore", package: "OpenDMS"),
                .product(name: "OpenDMSPlatform", package: "OpenDMS"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXFoundationModels", package: "mlx-swift-lm"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        .executableTarget(
            name: "opendms-eval",
            dependencies: [
                "OpenDMSMLX",
                .product(name: "OpenDMSCore", package: "OpenDMS"),
                .product(name: "OpenDMSPlatform", package: "OpenDMS"),
                .product(name: "OpenDMSSamples", package: "OpenDMS"),
            ]
        ),
        .testTarget(
            name: "OpenDMSEvalTests",
            dependencies: [
                "opendms-eval",
                .product(name: "OpenDMSCore", package: "OpenDMS"),
                .product(name: "OpenDMSPlatform", package: "OpenDMS"),
                .product(name: "OpenDMSSamples", package: "OpenDMS"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)

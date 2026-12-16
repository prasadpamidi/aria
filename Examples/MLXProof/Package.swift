// swift-tools-version: 6.4

import PackageDescription

// A5: Apple's MLXLanguageModel (mlx-swift-lm's MLXFoundationModels, iOS/macOS
// 27 SDK) beside HalyardMLX's MLXProvider, on the same weights, through the same
// Halyard session. Opt-in and outside Halyard's root package graph, like
// Examples/CoreAIProof.
let package = Package(
    name: "MLXProof",
    platforms: [
        .macOS(.v27),
        .iOS(.v27),
    ],
    dependencies: [
        .package(name: "halyard", path: "../..", traits: ["MLX"]),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", from: "3.32.3"),
    ],
    targets: [
        .testTarget(
            name: "MLXProofTests",
            dependencies: [
                .product(name: "Halyard", package: "halyard"),
                .product(name: "HalyardApple", package: "halyard"),
                .product(name: "HalyardMLX", package: "halyard"),
                .product(name: "HalyardTesting", package: "halyard"),
                .product(name: "MLXFoundationModels", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            ]
        ),
    ]
)

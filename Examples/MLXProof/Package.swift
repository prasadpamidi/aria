// swift-tools-version: 6.4

import PackageDescription

// A5: Apple's MLXLanguageModel (mlx-swift-lm's MLXFoundationModels, iOS/macOS
// 27 SDK) beside AriaMLX's MLXProvider, on the same weights, through the same
// Aria session. Opt-in and outside Aria's root package graph, like
// Examples/CoreAIProof.
let package = Package(
    name: "MLXProof",
    platforms: [
        .macOS(.v27),
        .iOS(.v27),
    ],
    dependencies: [
        .package(name: "aria", path: "../..", traits: ["MLX"]),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", from: "3.32.3"),
    ],
    targets: [
        .testTarget(
            name: "MLXProofTests",
            dependencies: [
                .product(name: "Aria", package: "aria"),
                .product(name: "AriaApple", package: "aria"),
                .product(name: "AriaMLX", package: "aria"),
                .product(name: "AriaTesting", package: "aria"),
                .product(name: "MLXFoundationModels", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            ]
        ),
    ]
)

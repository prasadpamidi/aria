// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "CoreAIProof",
    platforms: [
        .iOS(.v27),
    ],
    dependencies: [
        .package(name: "halyard", path: "../.."),
        .package(
            url: "https://github.com/apple/coreai-models.git",
            revision: "de31ba508895c7aa3bdcc57f8837a23f13316871"
        ),
    ],
    targets: [
        .testTarget(
            name: "CoreAIProofTests",
            dependencies: [
                .product(name: "Halyard", package: "halyard"),
                .product(name: "HalyardApple", package: "halyard"),
                .product(name: "HalyardTesting", package: "halyard"),
                .product(name: "CoreAILM", package: "coreai-models"),
            ],
            resources: [
                .copy("Resources"),
            ]
        ),
    ]
)

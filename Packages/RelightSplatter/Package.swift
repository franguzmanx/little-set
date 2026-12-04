// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "RelightSplatter",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RelightSplatter", targets: ["RelightSplatter"]),
    ],
    dependencies: [
        .package(url: "https://github.com/scier/MetalSplatter.git", revision: "464eb37c55d90d7362a79120fdf8b50d4ae03296"),
    ],
    targets: [
        .target(
            name: "RelightSplatter",
            dependencies: [
                .product(name: "PLYIO", package: "MetalSplatter"),
                .product(name: "SplatIO", package: "MetalSplatter"),
            ],
            path: ".",
            exclude: ["LICENSE-MetalSplatter", "Package.swift"],
            sources: ["Sources"],
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)

// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "LiveSplat",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/scier/MetalSplatter.git", revision: "464eb37c55d90d7362a79120fdf8b50d4ae03296"),
        .package(path: "../Packages/RelightSplatter"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "LiveSplat",
            dependencies: [
                .product(name: "MetalSplatter", package: "MetalSplatter"),
                .product(name: "SplatIO", package: "MetalSplatter"),
                .product(name: "RelightSplatter", package: "RelightSplatter"),
                .product(name: "Sparkle", package: "Sparkle"),
                "LittleSetAccount",
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(name: "LittleSetAccount", path: "Sources/Account"),
        .testTarget(name: "LittleSetAccountTests", dependencies: ["LittleSetAccount"], path: "Tests/AccountTests"),
        .testTarget(name: "RoomTests", dependencies: ["LiveSplat"]),
    ]
)

// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RNDevTools",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RndtCore", targets: ["RndtCore"]),
        .executable(name: "RNDevTools", targets: ["RNDevTools"]),
    ],
    targets: [
        .binaryTarget(name: "rndt_ffiFFI", path: "RndtFFI.xcframework"),
        .target(
            name: "RndtCore",
            dependencies: ["rndt_ffiFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "RNDevTools",
            dependencies: ["RndtCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)

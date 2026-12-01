// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Clasp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Clasp", targets: ["Clasp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.13.0"),
    ],
    targets: [
        .target(name: "ClaspCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "Clasp",
            dependencies: ["ClaspCore", .product(name: "WhisperKit", package: "WhisperKit")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "ClaspCoreTests", dependencies: ["ClaspCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)

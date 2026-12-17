// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "OkayComputer",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Speech recognition, voice detection and the spoken voice. All of it runs on this Mac.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7", traits: ["NemoTextProcessing", "TTS"])
    ],
    targets: [
        .executableTarget(
            name: "OkayComputer",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)

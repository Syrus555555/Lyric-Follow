// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "LyricFollow",
    platforms: [.macOS(.v13)],
    dependencies: [
        // On-device OpenAI Whisper (Core ML) — much better than Apple Speech at recognising sung lyrics.
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.1.1"),
    ],
    targets: [
        .executableTarget(
            name: "LyricFollow",
            dependencies: [.product(name: "WhisperKit", package: "WhisperKit")],
            path: "Sources/LyricFollow"
        )
    ]
)

// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpeechStress",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "SpeechStress", targets: ["SpeechStressApp"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "SpeechStressCore", dependencies: ["CSQLite"]),
        .executableTarget(name: "SpeechStressApp", dependencies: ["SpeechStressCore"]),
        .testTarget(name: "SpeechStressCoreTests", dependencies: ["SpeechStressCore"]),
        .testTarget(name: "NativePipelineTests", dependencies: ["SpeechStressApp", "SpeechStressCore"])
    ],
    swiftLanguageModes: [.v5]
)

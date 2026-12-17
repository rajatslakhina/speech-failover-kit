// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpeechFailover",
    // Only the platforms CI builds: macOS (swift build / swift test) and iOS (xcodebuild, Simulator).
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "SpeechFailover", targets: ["SpeechFailover"]),
        .library(name: "SpeechFailoverUI", targets: ["SpeechFailoverUI"]),
    ],
    targets: [
        .target(name: "SpeechFailover"),
        .target(name: "SpeechFailoverUI", dependencies: ["SpeechFailover"]),
        .testTarget(name: "SpeechFailoverTests", dependencies: ["SpeechFailover"]),
    ]
)

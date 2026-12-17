// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MeetRecorder",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "MeetRecorder", targets: ["MeetRecorder"]),
        .executable(name: "meetrec-probe", targets: ["meetrec-probe"]),
    ],
    targets: [
        .target(name: "RecorderCore"),
        .target(name: "AudioCapture", dependencies: ["RecorderCore"]),
        .target(name: "LibraryUI", dependencies: ["RecorderCore"]),
        .executableTarget(name: "meetrec-probe", dependencies: ["RecorderCore", "AudioCapture"]),
        .executableTarget(name: "MeetRecorder", dependencies: ["RecorderCore", "AudioCapture", "LibraryUI"]),
        .testTarget(name: "RecorderCoreTests", dependencies: ["RecorderCore"]),
    ],
    swiftLanguageModes: [.v5]
)

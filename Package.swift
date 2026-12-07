// swift-tools-version: 6.0
import PackageDescription

let targets: [Target] = [
    // SQLite comes from the macOS SDK module (SQLite3); no third-party dependency.
    .target(name: "LaunchBoardCore"),
    .executableTarget(name: "LaunchBoard", dependencies: ["LaunchBoardCore"]),
    .executableTarget(name: "LaunchBoardCLI", dependencies: ["LaunchBoardCore"]),
    .executableTarget(name: "LaunchBoardCollector", dependencies: ["LaunchBoardCore"]),
    .testTarget(name: "LaunchBoardCoreTests", dependencies: ["LaunchBoardCore"]),
    .testTarget(name: "LaunchBoardUITests", dependencies: ["LaunchBoard", "LaunchBoardCore"]),
]

let package = Package(
    name: "LaunchBoard", platforms: [.macOS("26.0")],
    products: [
        .executable(name: "LaunchBoard", targets: ["LaunchBoard"]),
        // Lowercase helper names would collide with "LaunchBoard" on a case-insensitive volume, so they carry a suffix in .build;
        // build-app.sh installs them as Contents/Helpers/launchboard and launchboard-collector.
        .executable(name: "launchboard-cli", targets: ["LaunchBoardCLI"]),
        .executable(name: "launchboard-collector", targets: ["LaunchBoardCollector"]),
    ],
    targets: targets
)

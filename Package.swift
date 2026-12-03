// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "claude-call",
    platforms: [.macOS("26.0"), .watchOS("26.0")],
    products: [
        .library(name: "ClaudeCallKit", targets: ["ClaudeCallKit"]),
        .executable(name: "claude-call", targets: ["claude-call"]),
    ],
    targets: [
        .target(name: "ClaudeCallKit"),
        .target(name: "ClaudeCallRelay", dependencies: ["ClaudeCallKit"]),
        .executableTarget(name: "claude-call", dependencies: ["ClaudeCallRelay"]),
        .testTarget(name: "ClaudeCallKitTests", dependencies: ["ClaudeCallKit"]),
        .testTarget(name: "ClaudeCallRelayTests", dependencies: ["ClaudeCallRelay"]),
    ]
)

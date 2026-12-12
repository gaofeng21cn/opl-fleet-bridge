// swift-tools-version: 6.0
import PackageDescription

let menuBar: Target.Dependency = .product(name: "OPLMacMenuBarKit", package: "opl-menubar-kit")
let sparkle: Target.Dependency = .product(name: "Sparkle", package: "Sparkle")
let bridge: Target.Dependency = "BridgePanels"
let ui = [menuBar, sparkle, bridge]
let rpath: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]

let package = Package(
    name: "opl-fleet-bridge",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "OPLFleetBridge", targets: ["OPLFleetBridge"]),
        .executable(name: "OPLPulseFuelPlugin", targets: ["OPLFleetAgent"]),
        .executable(name: "OPLFleetLinkPlugin", targets: ["OPLFleetLinkMenuBar"]),
        .executable(name: "OPLFleetHostPlugin", targets: ["GeminiCompanion"]),
        .executable(name: "CodexModelManager", targets: ["CodexModelManager"]),
        .executable(name: "CodexModelSync", targets: ["CodexModelSync"]),
        .executable(name: "opl-fleet-agent-headless", targets: ["OPLFleetAgentHeadless"]),
        .executable(name: "opl-fleet-agent-snapshot", targets: ["OPLFleetAgentSnapshot"]),
        .executable(name: "OPLFleetAgentProvider", targets: ["OPLFleetAgentProvider"]),
    ],
    dependencies: [
        .package(url: "https://github.com/gaofeng21cn/opl-menubar-kit", exact: "0.10.1"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
        .package(url: "https://github.com/LebJe/TOMLKit.git", from: "0.6.0"),
    ],
    targets: [
        .target(name: "BridgePanels", dependencies: [
            menuBar, sparkle, .product(name: "OPLFleetBridgeKit", package: "opl-menubar-kit"),
        ], path: "macos/OPLFleetBridgeKit"),
        .executableTarget(name: "OPLFleetBridge", dependencies: ui, path: "macos/OPLFleetBridgeApp", linkerSettings: rpath),
        .target(name: "OPLFleetAgentCore", path: "modules/pulse-fuel/Sources/OPLFleetAgentCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "OPLFleetAgent", dependencies: ui + ["OPLFleetAgentCore"], path: "modules/pulse-fuel/Sources/OPLFleetAgent", linkerSettings: rpath),
        .executableTarget(name: "OPLFleetAgentHeadless", dependencies: ["OPLFleetAgentCore"], path: "modules/pulse-fuel/Sources/OPLFleetAgentHeadless"),
        .executableTarget(name: "OPLFleetAgentSnapshot", dependencies: ["OPLFleetAgentCore"], path: "modules/pulse-fuel/Sources/OPLFleetAgentSnapshot"),
        .executableTarget(name: "OPLFleetAgentProvider", dependencies: ["OPLFleetAgentCore"], path: "modules/pulse-fuel/Sources/OPLFleetAgentProvider"),
        .executableTarget(name: "OPLFleetLinkMenuBar", dependencies: ui, path: "modules/fleet-link/Sources/OPLFleetLinkMenuBar", linkerSettings: rpath),
        .executableTarget(name: "GeminiCompanion", dependencies: ui, path: "modules/fleet-host/Sources/GeminiCompanion", linkerSettings: rpath),
        .target(name: "CodexModelCore", dependencies: [menuBar, .product(name: "TOMLKit", package: "TOMLKit")], path: "modules/gateway/Sources/CodexModelCore"),
        .executableTarget(name: "CodexModelManager", dependencies: ui + ["CodexModelCore"], path: "modules/gateway/Sources/CodexModelManager", linkerSettings: rpath),
        .executableTarget(name: "CodexModelSync", dependencies: ["CodexModelCore"], path: "modules/gateway/Sources/CodexModelSync"),
        .testTarget(name: "OPLFleetAgentCoreTests", dependencies: ["OPLFleetAgentCore"], path: "modules/pulse-fuel/Tests/OPLFleetAgentCoreTests"),
        .testTarget(name: "OPLFleetAgentAppTests", dependencies: ["OPLFleetAgent", "OPLFleetAgentCore", menuBar], path: "modules/pulse-fuel/Tests/OPLFleetAgentAppTests"),
        .testTarget(name: "OPLFleetLinkMenuBarTests", dependencies: ["OPLFleetLinkMenuBar"], path: "modules/fleet-link/Tests/OPLFleetLinkMenuBarTests"),
        .testTarget(name: "GeminiCompanionTests", dependencies: ["GeminiCompanion", bridge], path: "modules/fleet-host/Tests/GeminiCompanionTests"),
        .testTarget(name: "CodexModelManagerTests", dependencies: ["CodexModelManager", "CodexModelCore"], path: "modules/gateway/Tests/CodexModelManagerTests"),
    ],
    swiftLanguageModes: [.v5]
)

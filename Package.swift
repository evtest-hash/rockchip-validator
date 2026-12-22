// swift-tools-version: 5.9
import PackageDescription

// ValidationCore runs one board. The macOS app owns its window, rkval is
// the headless entry point on both hosts. Neither belongs in the core.
var packages: [Package.Dependency] = []
var coreDependencies: [Target.Dependency] = []
var testDependencies: [Target.Dependency] = ["ValidationCore", "ValidationSession"]
var targets: [Target] = []
var excludedTests: [String] = []

#if os(macOS)
targets.append(.executableTarget(name: "RockchipValidator", dependencies: ["ValidationCore", "ValidationSession"]))
testDependencies.append("RockchipValidator")
#elseif os(Linux)
// macOS uses the system CryptoKit. Avoid a package fetch on existing Mac builds.
packages.append(.package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"))
coreDependencies.append(.product(name: "Crypto", package: "swift-crypto"))
packages.append(.package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.17.0"))
packages.append(.package(url: "https://github.com/swift-server/swift-service-lifecycle.git", exact: "2.8.0"))
targets.append(.executableTarget(name: "ValidatorServer", dependencies: [
    "ValidationCore", "ValidationSession", .product(name: "Hummingbird", package: "hummingbird"),
    .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
], exclude: ["Public"]))
excludedTests = ["DockAttentionTests.swift", "QuitGuardTests.swift", "QuitGuardWiringTests.swift"]
#endif

targets += [
    .target(name: "ValidationCore", dependencies: coreDependencies,
            resources: [.copy("Resources/payloads")]),
    .target(name: "ValidationSession", dependencies: ["ValidationCore"]),
    .testTarget(name: "ValidationSessionTests", dependencies: ["ValidationSession", "ValidationCore"]),
    .executableTarget(name: "rkval", dependencies: ["ValidationCore"]),
    .testTarget(name: "ValidationCoreTests", dependencies: testDependencies, exclude: excludedTests),
]

let package = Package(
    name: "RockchipValidator",
    platforms: [.macOS(.v13)],
    dependencies: packages,
    targets: targets
)

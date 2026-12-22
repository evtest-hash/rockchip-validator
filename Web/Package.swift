// swift-tools-version: 6.0
import PackageDescription

// A separate Swift SDK builds the browser code. The native app stays on its own toolchain.
let package = Package(
    name: "ValidatorWeb",
    dependencies: [
        .package(url: "https://github.com/swiftwasm/JavaScriptKit.git", exact: "0.25.0"),
    ],
    targets: [
        .executableTarget(name: "ValidatorWeb", dependencies: [
            .product(name: "JavaScriptKit", package: "JavaScriptKit"),
        ]),
    ]
)

// swift-tools-version: 6.0
// AutoColorKit — automatic video color correction (see PLAN.md, Appendix B.1).
import PackageDescription

/// Library code is optimized even in debug builds: the canonical CPU Double solver evaluates all 36,864 proxy pixels
/// per candidate (G.5), which is impractically slow at -Onone. Tests keep `@testable` access (SwiftPM still passes
/// -enable-testing in debug).
let libraryFlags: [SwiftSetting] = [.swiftLanguageMode(.v6), .unsafeFlags(["-O"], .when(configuration: .debug))]

let package = Package(
    name: "AutoColorKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "AutoColorKit", targets: ["AutoColorKit"]),
        .executable(name: "autocolor", targets: ["autocolor"]),
    ],
    targets: [
        .target(name: "AutoColorCore", swiftSettings: libraryFlags),
        .target(
            name: "AutoColorRender",
            dependencies: ["AutoColorCore"],
            resources: [.process("Shaders")],
            swiftSettings: libraryFlags
        ),
        .target(
            name: "AutoColorAnalysis",
            dependencies: ["AutoColorCore", "AutoColorRender"],
            swiftSettings: libraryFlags
        ),
        .target(
            name: "AutoColorStrategies",
            dependencies: ["AutoColorCore", "AutoColorAnalysis", "AutoColorRender"],
            swiftSettings: libraryFlags
        ),
        .target(
            name: "AutoColorKit",
            dependencies: ["AutoColorCore", "AutoColorRender", "AutoColorAnalysis", "AutoColorStrategies"],
            swiftSettings: libraryFlags
        ),
        .executableTarget(
            name: "autocolor",
            dependencies: ["AutoColorKit", "AutoColorCore", "AutoColorAnalysis", "AutoColorStrategies", "AutoColorRender"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AutoColorTestSupport",
            dependencies: ["AutoColorCore", "AutoColorRender", "AutoColorAnalysis"],
            path: "Tests/AutoColorTestSupport",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AutoColorCoreTests",
            dependencies: ["AutoColorCore", "AutoColorTestSupport"],
            resources: [.copy("Golden")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AutoColorRenderTests",
            dependencies: ["AutoColorRender", "AutoColorCore", "AutoColorTestSupport"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AutoColorAnalysisTests",
            dependencies: ["AutoColorAnalysis", "AutoColorCore", "AutoColorRender", "AutoColorTestSupport"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AutoColorStrategiesTests",
            dependencies: ["AutoColorStrategies", "AutoColorAnalysis", "AutoColorCore", "AutoColorTestSupport"],
            resources: [.copy("Golden")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AutoColorKitTests",
            dependencies: ["AutoColorKit", "AutoColorCore", "AutoColorAnalysis", "AutoColorStrategies", "AutoColorRender", "AutoColorTestSupport"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)

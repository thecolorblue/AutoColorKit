// swift-tools-version: 6.0
// AutoColorKit — automatic video color correction (see PLAN.md, Appendix B.1).
import PackageDescription

let package = Package(
    name: "AutoColorKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "AutoColorKit", targets: ["AutoColorKit"]),
        .executable(name: "autocolor", targets: ["autocolor"]),
    ],
    targets: [
        .target(name: "AutoColorCore", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(
            name: "AutoColorRender",
            dependencies: ["AutoColorCore"],
            resources: [.copy("Shaders")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AutoColorAnalysis",
            dependencies: ["AutoColorCore", "AutoColorRender"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AutoColorStrategies",
            dependencies: ["AutoColorCore", "AutoColorAnalysis", "AutoColorRender"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AutoColorKit",
            dependencies: ["AutoColorCore", "AutoColorRender", "AutoColorAnalysis", "AutoColorStrategies"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "autocolor",
            dependencies: ["AutoColorKit"],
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
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AutoColorKitTests",
            dependencies: ["AutoColorKit", "AutoColorCore", "AutoColorAnalysis", "AutoColorStrategies", "AutoColorRender", "AutoColorTestSupport"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)

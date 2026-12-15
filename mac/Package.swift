// swift-tools-version: 6.2
import PackageDescription

// The Mac app: SwiftUI + Liquid Glass on top, the Rust engine (crates/popcorntime-engine)
// as a helper process, libmpv for the picture. Builds with the Command Line Tools alone.
let package = Package(
    name: "PopcornTime",
    platforms: [.macOS(.v26)],
    targets: [
        .target(
            name: "CMpv",
            path: "Sources/CMpv",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-fobjc-arc", "-Wno-deprecated-declarations"])],
            linkerSettings: [
                .linkedFramework("Cocoa"), .linkedFramework("QuartzCore"),
                .linkedFramework("OpenGL"), .linkedFramework("CoreVideo"),
            ]
        ),
        .target(
            name: "PopcornCore",
            path: "Sources/PopcornCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "PopcornTime",
            dependencies: ["CMpv", "PopcornCore"],
            path: "Sources/PopcornTime"
        ),
        .testTarget(
            name: "PopcornCoreTests",
            dependencies: ["PopcornCore"],
            path: "Tests/PopcornCoreTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)

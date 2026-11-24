// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WindowDeckCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "WindowDeckCore", targets: ["WindowDeckCore"]),
    ],
    targets: [
        .target(
            name: "WindowDeckCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .testTarget(name: "WindowDeckCoreTests", dependencies: ["WindowDeckCore"]),
    ]
)

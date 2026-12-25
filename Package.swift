// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "QuoteTerminal",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "QuoteTerminal", targets: ["QuoteTerminal"]),
        .executable(name: "QuoteTermApp", targets: ["QuoteTerminalApp"]),
        .executable(name: "CoreSmoke", targets: ["CoreSmoke"])
    ],
    targets: [
        // Shared library: models, data layer, geometry, Metal canvas, memory probe
        .target(
            name: "Core",
            dependencies: [],
            resources: [.process("Resources")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // CLI verifier (self-contained, already validated)
        .executableTarget(
            name: "QuoteTerminal",
            dependencies: [],
            resources: [.process("Resources")]
        ),
        // SwiftUI interactive app (product name QuoteTermApp to avoid target-name clash)
        .executableTarget(
            name: "QuoteTerminalApp",
            dependencies: ["Core"]
        ),
        // Headless smoke test for the live bridge -> geometry -> GPU pipeline
        .executableTarget(
            name: "CoreSmoke",
            dependencies: ["Core"]
        )
    ]
)

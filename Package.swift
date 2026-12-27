// swift-tools-version:5.9
import PackageDescription

var targets: [Target] = [
    // SQLite and zlib for platforms that have no module for them (Linux); Apple platforms use the SDK's own SQLite3 module.
    .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
    .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
    // Pure logic: parsing, repo mapping, GitHub access, board building, notification planning. No Process, no AppKit.
    .target(
        name: "WaitBoardCore",
        dependencies: [
            .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            "CZlib",
        ],
        path: "Sources/WaitBoardCore",
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    // Relay protocol (the holder also plans Live Activity stages with WaitBoardActivity): envelope crypto, request signing, pairing, lease client, scoring, codecs. Not used in standalone mode.
    .target(
        name: "WaitBoardRelay",
        dependencies: ["WaitBoardCore", "WaitBoardActivity", .product(name: "Crypto", package: "swift-crypto")],
        path: "Sources/WaitBoardRelay"
    ),
    // The command line tool and everything that needs `Process` (gh, git, login shell): macOS and Linux.
    .target(
        name: "WaitBoardHost",
        dependencies: ["WaitBoardCore"],
        path: "Sources/WaitBoardHost"
    ),
    // The TypeScript engine in JavaScriptCore and the Mac shadow mode that checks it against the Swift engine (docs/engine/DESIGN.md 4, 7).
    // Empty on platforms without JavaScriptCore (every source is guarded by `canImport(JavaScriptCore)`).
    .target(
        name: "WaitBoardEngineJS",
        dependencies: ["WaitBoardCore"],
        path: "Sources/WaitBoardEngineJS",
        resources: [.copy("Resources/waitboard-engine.js"), .copy("Resources/waitboard-engine.js.map")]
    ),
    // The headless Linux agent (see docs/relay/DESIGN.md section 8).
    .executableTarget(
        name: "waitboard-agent",
        dependencies: [
            "WaitBoardCore", "WaitBoardRelay", "WaitBoardHost",
            .target(name: "WaitBoardAgentIPC", condition: .when(platforms: [.macOS])),
            .target(name: "WaitBoardAgentRelay", condition: .when(platforms: [.macOS])),
        ],
        path: "Sources/waitboard-agent",
        exclude: ["IPC", "Relay"]
    ),
    // The relay of this Mac inside the agent: host, sensors and the mac-host state machine (docs/design/relay-in-agent.md). macOS only: IOKit, Network, CoreGraphics.
    .target(
        name: "WaitBoardAgentRelay",
        dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardHost", "WaitBoardAgentIPC"],
        path: "Sources/waitboard-agent/Relay"
    ),
    // The agent's local IPC endpoint (LilasIPC protocol 1.0). macOS only: the vendored package uses Darwin and Security.
    .target(
        name: "WaitBoardAgentIPC",
        dependencies: [
            "WaitBoardCore", "WaitBoardHost",
            .product(name: "LilasIPC", package: "LilasIPC", condition: .when(platforms: [.macOS])),
            .product(name: "LilasIPCServer", package: "LilasIPC", condition: .when(platforms: [.macOS])),
        ],
        path: "Sources/waitboard-agent/IPC"
    ),
    // The Swift side of the conformance suite (packages/conformance): speaks the JSON-lines driver protocol on stdin and stdout.
    .executableTarget(
        name: "wb-conformance-swift",
        dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardActivity", .product(name: "Crypto", package: "swift-crypto")],
        path: "Sources/wb-conformance-swift"
    ),
    // Live Activity content, the rules that start, update and end it, and the seal of the card for a phone's widget. Core and Crypto only, so the widget extension can link it without the relay.
    .target(
        name: "WaitBoardActivity",
        dependencies: ["WaitBoardCore", .product(name: "Crypto", package: "swift-crypto")],
        path: "Sources/WaitBoardActivity"
    ),
    // How the app talks to waitboard-agent (IPC client, reconnect, IPC data -> app model). macOS only, like the IPC server it speaks to.
    .target(
        name: "WaitBoardAgentLink",
        dependencies: [
            "WaitBoardCore", "WaitBoardAgentIPC",
            .product(name: "LilasIPC", package: "LilasIPC", condition: .when(platforms: [.macOS])),
        ],
        path: "Sources/WaitBoardAgentLink"
    ),
    .testTarget(
        name: "WaitBoardAgentLinkTests",
        dependencies: [
            "WaitBoardCore", "WaitBoardAgentIPC", "WaitBoardAgentLink",
            .product(name: "LilasIPC", package: "LilasIPC", condition: .when(platforms: [.macOS])),
            .product(name: "LilasIPCServer", package: "LilasIPC", condition: .when(platforms: [.macOS])),
        ],
        path: "Tests/WaitBoardAgentLinkTests"
    ),
    .testTarget(
        name: "WaitBoardCoreTests",
        dependencies: ["WaitBoardCore", "WaitBoardHost", .target(name: "CSQLite", condition: .when(platforms: [.linux]))],
        path: "Tests/WaitBoardCoreTests"
    ),
    .testTarget(
        name: "WaitBoardAgentIPCTests",
        dependencies: [
            "WaitBoardCore", "WaitBoardHost", "WaitBoardAgentIPC",
            // Launched as a process by AgentProcessTests.
            "waitboard-agent",
            .product(name: "LilasIPC", package: "LilasIPC", condition: .when(platforms: [.macOS])),
            .product(name: "LilasIPCServer", package: "LilasIPC", condition: .when(platforms: [.macOS])),
        ],
        path: "Tests/WaitBoardAgentIPCTests"
    ),
    .testTarget(
        name: "WaitBoardEngineJSTests",
        dependencies: ["WaitBoardCore", "WaitBoardEngineJS", "WaitBoardRelay"],
        path: "Tests/WaitBoardEngineJSTests"
    ),
    .testTarget(
        name: "WaitBoardAgentRelayTests",
        dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardHost", "WaitBoardAgentIPC", "WaitBoardAgentRelay"],
        path: "Tests/WaitBoardAgentRelayTests"
    ),
    .testTarget(
        name: "WaitBoardRelayTests",
        dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardActivity"],
        path: "Tests/WaitBoardRelayTests"
    ),
]

#if os(macOS)
// The iPhone app's logic uses Combine, which Linux lacks: Apple platforms only.
targets.append(contentsOf: [
    // The iPhone app's logic (foreground holder on the JavaScriptCore engine, relay runtime, NSE decrypt and de-duplication, Live Activity state).
    // Pure Swift with no UIKit, so `swift test` covers it on macOS; the app, extensions and widget live in ios/ (XcodeGen).
    .target(
        name: "WaitBoardPhone",
        dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardEngineJS", "WaitBoardActivity"],
        path: "Sources/WaitBoardPhone"
    ),
    .testTarget(
        name: "WaitBoardPhoneTests",
        dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardEngineJS", "WaitBoardPhone", "WaitBoardActivity"],
        path: "Tests/WaitBoardPhoneTests"
    ),
])
// AppKit panel, SwiftUI views, settings window.
targets.append(.executableTarget(
    name: "WaitBoard",
    dependencies: ["WaitBoardCore", "WaitBoardRelay", "WaitBoardHost", "WaitBoardEngineJS", "WaitBoardAgentLink"],
    path: "Sources/WaitBoard"
))
#endif

var products: [Product] = [
    .library(name: "WaitBoardCore", targets: ["WaitBoardCore"]),
    .library(name: "WaitBoardRelay", targets: ["WaitBoardRelay"]),
    .library(name: "WaitBoardEngineJS", targets: ["WaitBoardEngineJS"]),
    .library(name: "WaitBoardActivity", targets: ["WaitBoardActivity"]),
    .executable(name: "waitboard-agent", targets: ["waitboard-agent"]),
]
#if os(macOS)
products.append(.library(name: "WaitBoardPhone", targets: ["WaitBoardPhone"]))
#endif

let package = Package(
    name: "WaitBoard",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        // Vendored from the Lilas repository; change it only with sync-lilas-ipc-vendor.sh. Linked by WaitBoardAgentIPC (macOS).
        .package(path: "Vendor/LilasIPC"),
    ],
    targets: targets
)

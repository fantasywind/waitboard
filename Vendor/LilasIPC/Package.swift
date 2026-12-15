// swift-tools-version:5.9
import PackageDescription

// Standalone on purpose: no dependency on any other Lilas Swift module and no
// path outside this directory, so the whole directory can be copied into
// another repository (for example under `Vendor/LilasIPC/`).
let package = Package(
    name: "LilasIPC",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LilasIPC", targets: ["LilasIPC"]),
        .library(name: "LilasIPCServer", targets: ["LilasIPCServer"]),
        .executable(name: "lilas-ipc-gate", targets: ["lilas-ipc-gate"]),
    ],
    targets: [
        .target(name: "LilasIPC"),
        .target(name: "LilasIPCServer", dependencies: ["LilasIPC"]),
        .executableTarget(name: "lilas-ipc-gate", dependencies: ["LilasIPC", "LilasIPCServer"]),
        .testTarget(
            name: "LilasIPCGateTests",
            dependencies: ["lilas-ipc-gate", "LilasIPCServer", "LilasIPC"]
        ),
        .testTarget(
            name: "LilasIPCTests",
            dependencies: ["LilasIPC"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "LilasIPCServerTests",
            dependencies: ["LilasIPCServer", "LilasIPC"],
            resources: [.copy("Fixtures")]
        ),
    ]
)

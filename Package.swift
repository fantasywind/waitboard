// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WaitBoard",
    platforms: [.macOS(.v13)],
    targets: [
        // Pure logic: parsing, repo mapping, GitHub access, board building, notification planning.
        .target(
            name: "WaitBoardCore",
            path: "Sources/WaitBoardCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // AppKit panel, SwiftUI views, settings window.
        .executableTarget(
            name: "WaitBoard",
            dependencies: ["WaitBoardCore"],
            path: "Sources/WaitBoard"
        ),
        .testTarget(
            name: "WaitBoardCoreTests",
            dependencies: ["WaitBoardCore"],
            path: "Tests/WaitBoardCoreTests"
        ),
    ]
)

// swift-tools-version:5.9
// Reads what the relay stores with the identities and vault keys of the e2e run (scripts/relay-e2e.sh). Not part of the product.
import PackageDescription

let package = Package(
    name: "relay-e2e-checker",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "WaitBoard", path: "../../..")],
    targets: [.executableTarget(name: "checker", dependencies: [.product(name: "WaitBoardRelay", package: "WaitBoard")])]
)

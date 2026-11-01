// swift-tools-version: 6.2
import PackageDescription

// The maintainer's side of encrypted traces: makes the key a public app is
// built with, and opens the `.trace` files people attach to issues. Its own
// package so the main one gains no executable target; it reads the format
// through DebugTrace itself (DebugTraceEncryption).
let package = Package(
    name: "debugtrace-decrypt",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../..")],
    targets: [
        .executableTarget(
            name: "debugtrace-decrypt",
            dependencies: [.product(name: "DebugTrace", package: "DebugTrace")],
            path: "Sources"),
    ]
)

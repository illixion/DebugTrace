// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DebugTrace",
    defaultLocalization: "en",
    // Deliberately lower than RAVESDK's iOS 26 floor: web-yt-dlp's player and
    // RegentChat target iOS 18 and are meant to adopt this too. That floor is
    // the reason this is its own package rather than a RAVESDK target (see
    // CLAUDE.md). macOS is declared so `swift test` has a host, and because
    // Longwave's and Oneiros's Mac targets link it. watchOS is not declared.
    platforms: [.iOS(.v17), .tvOS(.v17), .visionOS(.v1), .macOS(.v14), .watchOS(.v10)],
    products: [
        // The logging facility alone: `DebugLogger`, the sink protocol and hub,
        // and the built-in sinks. No dependencies, Foundation and os only, and
        // it builds on Linux. A package that only logs links this, not DebugTrace.
        .library(name: "DebugLog", targets: ["DebugLog"]),
        // The registry, the trace builder and the log/breadcrumb readers.
        // Safe for App Store builds and extensions: no listener, no UI.
        .library(name: "DebugTrace", targets: ["DebugTrace"]),
        // The capture/share/upload sheet.
        .library(name: "DebugTraceUI", targets: ["DebugTraceUI"]),
        // The HTTP + MCP listener over the registry. Its own product so a
        // submission build can leave it unlinked entirely.
        .library(name: "DebugTraceServer", targets: ["DebugTraceServer"]),
        // Live code patching for development builds (`_inject`). Its own
        // product so a submission build can leave it unlinked.
        .library(name: "DebugTraceInject", targets: ["DebugTraceInject"]),
    ],
    targets: [
        // Emitters and sinks for log lines. Depends on nothing, by design:
        // see Docs/logging-and-privacy.md.
        .target(name: "DebugLog"),
        // Re-exports DebugLog, and is one sink on it plus the readers.
        .target(name: "DebugTrace", dependencies: ["DebugLog", "DebugTraceSystemLog"]),
        // The unified log captured in process: C, because its hook runs inside
        // every os_log call in the app, on the logging thread. The hook uses a
        // private libsystem_trace symbol, so it is compiled in only for
        // development builds: Debug here, and Release builds by Apparition's
        // builder (build-and-sign, Store deploys), which pass
        // DEBUGTRACE_DEVELOPMENT_BUILD=1 on the xcodebuild command line. An
        // App Store archive gets a stub without the symbol's name.
        .target(name: "DebugTraceSystemLog",
                cSettings: [.define("DEBUGTRACE_DEVELOPMENT_BUILD", to: "1", .when(configuration: .debug))]),
        .target(name: "DebugTraceUI", dependencies: ["DebugTrace"]),
        .target(name: "DebugTraceServer", dependencies: ["DebugTrace", "DebugTraceSampler"]),
        // `_profile`'s stack walker: C, because the code that runs while another
        // thread is suspended must not allocate or touch the Swift runtime.
        .target(name: "DebugTraceSampler"),
        .target(name: "DebugTraceEntryBridge"),
        .target(name: "DebugTraceInject", dependencies: ["DebugTrace", "DebugTraceEntryBridge"]),
        .testTarget(name: "DebugTraceInjectTests", dependencies: ["DebugTraceInject", "DebugTraceServer"]),
        .testTarget(name: "DebugLogTests", dependencies: ["DebugLog"]),
        .testTarget(name: "DebugTraceTests", dependencies: ["DebugTrace"]),
        .testTarget(name: "DebugTraceServerTests", dependencies: ["DebugTraceServer"]),
    ]
)

// Evaluated on Linux (RoboFrame's Pi kiosk builds RAVENet, which logs through
// DebugLog), the package offers only the logging facility: everything else
// needs Apple frameworks. `swift build` and `swift test` there then work.
#if os(Linux)
let portableTargets: Set<String> = ["DebugLog", "DebugLogTests"]
package.targets.removeAll { !portableTargets.contains($0.name) }
package.products.removeAll { !portableTargets.contains($0.name) }
#endif

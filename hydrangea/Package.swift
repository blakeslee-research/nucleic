// swift-tools-version: 6.2
import Foundation
import PackageDescription

// TailscaleKit has no SwiftPM distribution. Declare its binary target only when
// the locally built artifact exists; HydrangeaTailnet builds without it. In the monorepo,
// scripts/build-tailscalekit.sh (`make tailscalekit`) stages it here.
let tailscaleKitAvailable = FileManager.default.fileExists(
    atPath: Context.packageDirectory + "/third_party/TailscaleKit/TailscaleKit.xcframework")

// The embedding app's build channel (the monorepo's NUCLEIC_CHANNEL). HydrangeaMesh keys its
// per-channel LAN port and tailnet node name on it so coexisting channels do not contend.
// Absent (standalone SDK builds, child CI) means the dev channel. Keep this mapping identical
// to the monorepo root manifest's.
let channelDefine: String = {
    switch (Context.environment["NUCLEIC_CHANNEL"] ?? "dev").lowercased() {
    case "stable", "prod", "release": return "NUCLEIC_STABLE"
    case "rc", "candidate": return "NUCLEIC_RC"
    case "beta": return "NUCLEIC_BETA"
    case "canary": return "NUCLEIC_CANARY"
    default: return "NUCLEIC_DEV"
    }
}()

// Windows protocol-only CI leg (the monorepo's docs/WINDOWS_PORT.md §13): `HYDRANGEA_PROTOCOL_ONLY=1`
// narrows the Windows manifest to HydrangeaProtocol and its tests, because `swift test` builds every
// declared target. Manifest-evaluation-time env, like NUCLEIC_CHANNEL; ignored on other platforms.
#if os(Windows)
let protocolOnly = Context.environment["HYDRANGEA_PROTOCOL_ONLY"] == "1"
#else
let protocolOnly = false
#endif

let protocolTarget: Target = .target(
    name: "HydrangeaProtocol",
    dependencies: [
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
        .product(
            name: "NIOCore", package: "swift-nio",
            condition: .when(platforms: [.linux, .windows])),
        .product(
            name: "NIOPosix", package: "swift-nio",
            condition: .when(platforms: [.linux, .windows])),
        .product(
            name: "NIOHTTP1", package: "swift-nio",
            condition: .when(platforms: [.linux, .windows])),
        .product(
            name: "NIOWebSocket", package: "swift-nio",
            condition: .when(platforms: [.linux, .windows])),
        .product(
            name: "NIOFoundationCompat", package: "swift-nio",
            condition: .when(platforms: [.linux, .windows])),
        .product(
            name: "NIOSSL", package: "swift-nio-ssl",
            condition: .when(platforms: [.linux, .windows])),
    ],
    linkerSettings: [
        .linkedLibrary("ws2_32", .when(platforms: [.windows])),
        .linkedLibrary("iphlpapi", .when(platforms: [.windows])),
    ])

let tailnetTarget: Target = .target(
    name: "HydrangeaTailnet",
    dependencies: ["HydrangeaProtocol"] + (tailscaleKitAvailable ? ["TailscaleKit"] : []))

let hydrangeaTransferTarget: Target = .target(
    name: "HydrangeaTransfer",
    dependencies: [
        "HydrangeaProtocol",
        "HydrangeaCore",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ])

let hydrangeaMeshTarget: Target = .target(
    name: "HydrangeaMesh",
    dependencies: [
        "HydrangeaProtocol", "HydrangeaTailnet", "HydrangeaTransfer", "HydrangeaCore",
        // `CastTip` and `WireSessionSummary` are Continuity's; SyncHostBridge names both.
        "HydrangeaContinuity",
    ],
    // LANListener.channelPreferredPort and the tailnet node name read the channel define.
    swiftSettings: [.define(channelDefine)])

let hydrangeaCoreTarget: Target = .target(
    name: "HydrangeaCore",
    dependencies: [
        "HydrangeaProtocol",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ])

let hydrangeaMirrorTarget: Target = .target(
    name: "HydrangeaMirror",
    dependencies: ["HydrangeaProtocol", "HydrangeaCore"])

let hydrangeaContinuityTarget: Target = .target(
    name: "HydrangeaContinuity",
    dependencies: ["HydrangeaProtocol"])

let hydrangeaNodeTarget: Target = .target(
    name: "HydrangeaNode",
    dependencies: [
        "HydrangeaProtocol",
        "HydrangeaTailnet",
        "HydrangeaMesh",
        "HydrangeaCore",
        "HydrangeaContinuity",
        "HydrangeaTransfer",
        "HydrangeaMirror",
    ])

// The remote transcript projection and its flat render-diff ABI: pure Foundation +
// HydrangeaProtocol model folding, with no UI framework and no conditional compilation.
// Positioned here ahead of Phase 13; the monorepo's NucleicRemoteProjection target stays
// live and unchanged, and the convergence gate maps both copies.
let remoteProjectionTarget: Target = .target(
    name: "HydrangeaRemoteProjection",
    dependencies: ["HydrangeaProtocol"])

// The unified projection store: schema-blind folding of wire DTOs into lineage, project pools,
// connectivity and approval buckets. Foundation + HydrangeaProtocol only, so every platform the
// protocol reaches — including iOS — can link it.
let projectionStoreTarget: Target = .target(
    name: "HydrangeaProjectionStore",
    dependencies: ["HydrangeaProtocol"])

// The agent-runtime port (docs/HYDRANGEA_RUNTIME_PORT.md): the backend protocol, its run/resume
// specs and process vocabulary, and the host port a runtime host implements. Foundation +
// HydrangeaProtocol only — no NIO, no Apple frameworks, no conditional platform code — so the app,
// a headless daemon and a test can each host it.
let runtimeTarget: Target = .target(
    name: "HydrangeaRuntime",
    dependencies: ["HydrangeaProtocol"])

// Shared test fixtures — in-memory channels, listeners and dialers, a scriptable host bridge,
// polling — for the SDK's own test targets and the embedding monorepo's app tests. Test-only: no
// production target may depend on it.
let testSupportTarget: Target = .target(
    name: "HydrangeaTestSupport",
    dependencies: [
        "HydrangeaProtocol", "HydrangeaCore", "HydrangeaMesh", "HydrangeaContinuity",
        "HydrangeaRuntime",
    ])

let protocolTestsTarget: Target = .testTarget(
    name: "HydrangeaProtocolTests",
    dependencies: ["HydrangeaProtocol"])

let runtimeTestsTarget: Target = .testTarget(
    name: "HydrangeaRuntimeTests",
    dependencies: ["HydrangeaRuntime", "HydrangeaProtocol", "HydrangeaTestSupport"])

let hydrangeaTestsTarget: Target = .testTarget(
    name: "HydrangeaCoreTests",
    dependencies: ["HydrangeaCore"])

let hydrangeaContinuityTestsTarget: Target = .testTarget(
    name: "HydrangeaContinuityTests",
    dependencies: ["HydrangeaContinuity", "HydrangeaProtocol", "HydrangeaTestSupport"])

let hydrangeaMeshTestsTarget: Target = .testTarget(
    name: "HydrangeaMeshTests",
    dependencies: [
        "HydrangeaMesh",
        "HydrangeaCore",
        "HydrangeaContinuity",
        "HydrangeaProtocol",
        "HydrangeaTailnet",
        "HydrangeaTestSupport",
    ])

let hydrangeaNodeTestsTarget: Target = .testTarget(
    name: "HydrangeaNodeTests",
    dependencies: [
        "HydrangeaNode", "HydrangeaProtocol", "HydrangeaCore", "HydrangeaTransfer",
        "HydrangeaMirror",
    ],
    exclude: ["Fixtures", "Drills/Scenarios"])

let hydrangeaMirrorTestsTarget: Target = .testTarget(
    name: "HydrangeaMirrorTests",
    dependencies: ["HydrangeaMirror", "HydrangeaProtocol", "HydrangeaCore"])

let hydrangeaTransferTestsTarget: Target = .testTarget(
    name: "HydrangeaTransferTests",
    dependencies: ["HydrangeaTransfer", "HydrangeaProtocol", "HydrangeaCore"])

let remoteProjectionTestsTarget: Target = .testTarget(
    name: "HydrangeaRemoteProjectionTests",
    dependencies: ["HydrangeaRemoteProjection", "HydrangeaProtocol"])

let projectionStoreTestsTarget: Target = .testTarget(
    name: "HydrangeaProjectionStoreTests",
    dependencies: ["HydrangeaProjectionStore", "HydrangeaProtocol"])

let allProducts: [Product] = [
    .library(name: "HydrangeaProtocol", targets: ["HydrangeaProtocol"]),
    .library(name: "HydrangeaTailnet", targets: ["HydrangeaTailnet"]),
    .library(name: "HydrangeaMesh", targets: ["HydrangeaMesh"]),
    .library(name: "HydrangeaCore", targets: ["HydrangeaCore"]),
    .library(name: "HydrangeaMirror", targets: ["HydrangeaMirror"]),
    .library(name: "HydrangeaContinuity", targets: ["HydrangeaContinuity"]),
    .library(name: "HydrangeaTransfer", targets: ["HydrangeaTransfer"]),
    .library(name: "HydrangeaNode", targets: ["HydrangeaNode"]),
    .library(name: "HydrangeaRemoteProjection", targets: ["HydrangeaRemoteProjection"]),
    .library(name: "HydrangeaProjectionStore", targets: ["HydrangeaProjectionStore"]),
    .library(name: "HydrangeaRuntime", targets: ["HydrangeaRuntime"]),
    // Test-only fixtures (see `testSupportTarget`); never linked by a production target.
    .library(name: "HydrangeaTestSupport", targets: ["HydrangeaTestSupport"]),
]

let allTargets: [Target] = [
    protocolTarget,
    tailnetTarget,
    hydrangeaTransferTarget,
    hydrangeaMeshTarget,
    hydrangeaCoreTarget,
    hydrangeaMirrorTarget,
    hydrangeaContinuityTarget,
    hydrangeaNodeTarget,
    remoteProjectionTarget,
    projectionStoreTarget,
    runtimeTarget,
    testSupportTarget,
    protocolTestsTarget,
    hydrangeaTestsTarget,
    hydrangeaContinuityTestsTarget,
    hydrangeaMeshTestsTarget,
    hydrangeaNodeTestsTarget,
    hydrangeaMirrorTestsTarget,
    hydrangeaTransferTestsTarget,
    remoteProjectionTestsTarget,
    projectionStoreTestsTarget,
    runtimeTestsTarget,
] + (tailscaleKitAvailable
    ? [.binaryTarget(
        name: "TailscaleKit",
        path: "third_party/TailscaleKit/TailscaleKit.xcframework")]
    : [])

let package = Package(
    name: "Hydrangea",
    platforms: [.macOS("27.0"), .iOS("18.1")],
    products: protocolOnly
        ? [.library(name: "HydrangeaProtocol", targets: ["HydrangeaProtocol"])]
        : allProducts,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.3"),
        .package(
            url: "https://github.com/Joannis/swift-nio-ssl.git",
            revision: "bc3bd90098701c6c1d7aa6275b6911860fe9d439"),
    ],
    targets: protocolOnly ? [protocolTarget, protocolTestsTarget] : allTargets
)

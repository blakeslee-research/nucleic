// swift-tools-version: 6.2
import Foundation
import PackageDescription

// TailscaleKit has no SwiftPM distribution. Declare its binary target only when
// the locally built artifact exists; HydrangeaTailnet builds without it.
let tailscaleKitAvailable = FileManager.default.fileExists(
    atPath: Context.packageDirectory + "/third_party/TailscaleKit/TailscaleKit.xcframework")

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
    ])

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

let protocolTestsTarget: Target = .testTarget(
    name: "HydrangeaProtocolTests",
    dependencies: ["HydrangeaProtocol"])

let hydrangeaTestsTarget: Target = .testTarget(
    name: "HydrangeaCoreTests",
    dependencies: ["HydrangeaCore"])

let hydrangeaContinuityTestsTarget: Target = .testTarget(
    name: "HydrangeaContinuityTests",
    dependencies: ["HydrangeaContinuity", "HydrangeaProtocol"])

let hydrangeaMeshTestsTarget: Target = .testTarget(
    name: "HydrangeaMeshTests",
    dependencies: [
        "HydrangeaMesh",
        "HydrangeaCore",
        "HydrangeaProtocol",
        "HydrangeaTailnet",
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

let package = Package(
    name: "Hydrangea",
    platforms: [.macOS("27.0"), .iOS("18.1")],
    products: [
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
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.3"),
        .package(
            url: "https://github.com/Joannis/swift-nio-ssl.git",
            revision: "bc3bd90098701c6c1d7aa6275b6911860fe9d439"),
    ],
    targets: [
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
        protocolTestsTarget,
        hydrangeaTestsTarget,
        hydrangeaContinuityTestsTarget,
        hydrangeaMeshTestsTarget,
        hydrangeaNodeTestsTarget,
        hydrangeaMirrorTestsTarget,
        hydrangeaTransferTestsTarget,
        remoteProjectionTestsTarget,
        projectionStoreTestsTarget,
    ] + (tailscaleKitAvailable
        ? [.binaryTarget(
            name: "TailscaleKit",
            path: "third_party/TailscaleKit/TailscaleKit.xcframework")]
        : [])
)

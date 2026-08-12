// swift-tools-version: 6.2
import Foundation
import PackageDescription

// TailscaleKit has no SwiftPM distribution. Declare its binary target only when
// the locally built artifact exists; NucleicTailnet builds without it.
let tailscaleKitAvailable = FileManager.default.fileExists(
    atPath: Context.packageDirectory + "/third_party/TailscaleKit/TailscaleKit.xcframework")

let protocolTarget: Target = .target(
    name: "NucleicProtocol",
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
    name: "NucleicTailnet",
    dependencies: ["NucleicProtocol"] + (tailscaleKitAvailable ? ["TailscaleKit"] : []))

let hydrangeaCoreTarget: Target = .target(
    name: "HydrangeaCore",
    dependencies: [
        "NucleicProtocol",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ])

let hydrangeaContinuityTarget: Target = .target(
    name: "HydrangeaContinuity",
    dependencies: ["NucleicProtocol"])

let protocolTestsTarget: Target = .testTarget(
    name: "NucleicProtocolTests",
    dependencies: ["NucleicProtocol"])

let hydrangeaTestsTarget: Target = .testTarget(
    name: "NucleicHydrangeaTests",
    dependencies: ["HydrangeaCore"])

let package = Package(
    name: "Hydrangea",
    platforms: [.macOS("27.0"), .iOS("18.1")],
    products: [
        .library(name: "NucleicProtocol", targets: ["NucleicProtocol"]),
        .library(name: "NucleicTailnet", targets: ["NucleicTailnet"]),
        .library(name: "HydrangeaCore", targets: ["HydrangeaCore"]),
        .library(name: "HydrangeaContinuity", targets: ["HydrangeaContinuity"]),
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
        hydrangeaCoreTarget,
        hydrangeaContinuityTarget,
        protocolTestsTarget,
        hydrangeaTestsTarget,
    ] + (tailscaleKitAvailable
        ? [.binaryTarget(
            name: "TailscaleKit",
            path: "third_party/TailscaleKit/TailscaleKit.xcframework")]
        : [])
)

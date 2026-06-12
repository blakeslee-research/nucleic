// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Nucleic",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "NucleicCore", targets: ["NucleicCore"]),
        .executable(name: "nucleic-spike", targets: ["nucleic-spike"]),
        .executable(name: "fake-claude", targets: ["fake-claude"]),
    ],
    targets: [
        .target(name: "NucleicCore"),
        .executableTarget(name: "nucleic-spike", dependencies: ["NucleicCore"]),
        .executableTarget(name: "fake-claude", dependencies: ["NucleicCore"]),
        .testTarget(
            name: "NucleicCoreTests",
            dependencies: ["NucleicCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)

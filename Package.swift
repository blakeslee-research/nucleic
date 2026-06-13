// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Nucleic",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "NucleicCore", targets: ["NucleicCore"]),
        .executable(name: "NucleicApp", targets: ["NucleicApp"]),
        .executable(name: "nucleic-spike", targets: ["nucleic-spike"]),
        .executable(name: "fake-claude", targets: ["fake-claude"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.2.0"),
    ],
    targets: [
        .target(
            name: "NucleicCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(
            name: "NucleicApp",
            dependencies: ["NucleicCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(name: "nucleic-spike", dependencies: ["NucleicCore"]),
        .executableTarget(name: "fake-claude", dependencies: ["NucleicCore"]),
        .testTarget(
            name: "NucleicCoreTests",
            dependencies: ["NucleicCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)

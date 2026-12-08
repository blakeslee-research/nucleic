import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaMesh
@testable import HydrangeaNode

/// A device's capabilities are a device property: every sync connection a node opens must carry
/// the node's true capability set (SDK design §7.1.1, §7.4 step 5), because the peer records an
/// attestation from whatever `Hello` arrives under this device's id. A client that carried the
/// protocol's honest-false defaults instead would read as the node *regressing* on that peer.
///
/// Protocol-only clients (iOS, `nucleic-smoke`, the Windows C ABI client) are separate devices and
/// keep honest `false`; they are not constructed by a node, so they are not enumerated here.
@Suite("HydrangeaNode client capabilities")
struct HydrangeaNodeClientCapabilityTests {

    /// Enumerates every place a `SyncClient` (the only thing that sends a `Hello`) is constructed
    /// by the mesh/node modules. Each must take its capabilities from `Config.clientCaps`, so a
    /// future client cannot ship the honest-false defaults from a node device. Adding a client
    /// here means routing it through the config and extending this list deliberately.
    @Test("every SyncClient built by the mesh and node modules takes Config.clientCaps")
    func everySyncClientConstructionCarriesTheOverlay() throws {
        let sources = try Self.sourcesRoot()
        var constructions = 0
        for module in ["HydrangeaMesh", "HydrangeaNode"] {
            let moduleURL = sources.appendingPathComponent(module)
            let enumerator = try #require(FileManager.default.enumerator(
                at: moduleURL, includingPropertiesForKeys: nil))
            for case let file as URL in enumerator where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                var cursor = text.startIndex
                while let range = text.range(of: "SyncClient(", range: cursor..<text.endIndex) {
                    cursor = range.upperBound
                    // Skip declarations/comments: a construction is preceded by `= `.
                    let lineStart = text[..<range.lowerBound].lastIndex(of: "\n")
                        .map { text.index(after: $0) } ?? text.startIndex
                    let prefix = text[lineStart..<range.lowerBound]
                    guard prefix.contains("= "), !prefix.contains("//") else { continue }
                    constructions += 1
                    let window = String(text[range.lowerBound...].prefix(900))
                    #expect(
                        window.contains("clientCaps: config.clientCaps("),
                        "\(file.lastPathComponent) builds a SyncClient without Config.clientCaps")
                    #expect(file.lastPathComponent == "PeerClient.swift")
                }
            }
        }
        // pair + reconnect. A new dial path must be added to this count on purpose.
        #expect(constructions == 2)
    }

    private static func sourcesRoot() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            let candidate = dir.appendingPathComponent("Sources/HydrangeaMesh")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return dir.appendingPathComponent("Sources")
            }
            dir.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }
}

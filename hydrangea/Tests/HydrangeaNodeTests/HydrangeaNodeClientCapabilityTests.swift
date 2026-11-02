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
    /// The one place the node-originated capability set is spelled out. A new capability a node
    /// can truthfully claim is added here, and `PeerClient.Config.clientCaps` must then carry it.
    private static func expectNodeCapabilities(
        _ caps: WireClientCapabilities, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(caps.canOpenSealedV2, sourceLocation: sourceLocation)
        #expect(caps.canRestoreHydrangeaRetainedRootsV1, sourceLocation: sourceLocation)
        #expect(caps.canReceiveStepEvents, sourceLocation: sourceLocation)
        #expect(caps.canReceiveLiveViews, sourceLocation: sourceLocation)
        #expect(caps.canReceiveByteStrings, sourceLocation: sourceLocation)
        #expect(caps.canHost, sourceLocation: sourceLocation)
        #expect(caps.canRunAgents, sourceLocation: sourceLocation)
        #expect(caps.canSyncRoster, sourceLocation: sourceLocation)
        #expect(caps.canCast, sourceLocation: sourceLocation)
        #expect(caps.canServeTreeApprovals, sourceLocation: sourceLocation)
        #expect(caps.canRouteAppMessages, sourceLocation: sourceLocation)
        #expect(caps.canServeUnifiedProjection, sourceLocation: sourceLocation)
        #expect(caps.canReadHydrangeaWriterHeads, sourceLocation: sourceLocation)
        #expect(
            caps.maxDecodableWireDialect == WireClientCapabilities(mesh: 1).maxDecodableWireDialect,
            sourceLocation: sourceLocation)
    }

    /// Both capability entry points (`pair` passes a storage posture, a plain read passes none)
    /// and every node shape (Mac, cloud runner, with and without an intelligence profile, direct
    /// path on and off) must advertise the same truthful set.
    @Test("every node-built PeerClient.Config advertises the node capability set")
    func nodeConfigsAdvertiseNodeCapabilities() {
        let posture = WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .optimize,
            hydrangeaRemainingBudgetBytes: 4_096,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: false)
        for kind in [PeerKind.mac, .cloud] {
            for direct in [true, false] {
                for profile in [nil, IntelligenceWorkerProfile(deviceClass: .desktop)] {
                    let config = PeerClient.Config(
                        deviceID: "node-\(kind.rawValue)", deviceLabel: "Node",
                        selfKind: kind, intelligenceProfile: profile,
                        directEnabled: direct, mirrorsHydrangea: true,
                        alwaysOn: kind == .cloud)
                    Self.expectNodeCapabilities(config.clientCaps)
                    Self.expectNodeCapabilities(config.clientCaps(hydrangeaStorage: posture))
                    Self.expectNodeCapabilities(config.clientCaps(hydrangeaStorage: nil))
                }
            }
        }
    }

    /// The protocol default must stay honest-false so a phone never attests for itself.
    @Test("protocol-only clients keep honest-false defaults")
    func protocolOnlyClientsStayHonest() {
        let phone = WireClientCapabilities(mesh: 1)
        #expect(!phone.canOpenSealedV2)
        #expect(!phone.canRestoreHydrangeaRetainedRootsV1)
        #expect(!phone.canReceiveByteStrings)
    }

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

import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The host-wide lifecycle requirements (C1 D6, plan §2.4), the `.pin` lease, the shared guest gate
/// transport and the container control-plane bring-up the SDK took over from the app.
@Suite("Workspace host lifecycle, pins, guest gate transport, control plane (C1 D6/X1)")
struct WorkspaceHostLifecycleTests {
    private let owner = SessionID(rawValue: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")

    /// A host with every required member and nothing else, so the lifecycle takes the defaults.
    private struct BareHost: WorkspaceHost {
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: [])
        }
        func currentPolicy() -> WorkspacePolicy { WorkspacePolicy() }
        var delegate: any WorkspaceHostDelegate { NoDelegate() }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(relayedSockets: [], controlBridgeGuestPath: "/b.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
    }

    /// A host that answers the inventory, so the default environment profile counts its containers.
    private struct InventoryHost: WorkspaceHost {
        let entries: [WorkspaceInventoryEntry]
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: [])
        }
        func currentPolicy() -> WorkspacePolicy { WorkspacePolicy() }
        var delegate: any WorkspaceHostDelegate { NoDelegate() }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(relayedSockets: [], controlBridgeGuestPath: "/b.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
        func inventory(_ families: WorkspaceFamilies) async -> WorkspaceInventory {
            WorkspaceInventory(containers: families.contains(.containers) ? entries : [])
        }
    }

    private struct NoDelegate: WorkspaceHostDelegate {}

    @Test("a pin lease round-trips as JSON and is fenced only by a newer generation of its owner")
    func pinLease() throws {
        let at = Date(timeIntervalSince1970: 1_000)
        let pin = WorkspacePinLease(owner: owner, ownerGeneration: 3, acquiredAt: at)
        let decoded = try JSONDecoder().decode(
            WorkspacePinLease.self, from: JSONEncoder().encode(pin))
        #expect(decoded == pin)
        let newer = WorkspacePinLease(owner: owner, ownerGeneration: 4, acquiredAt: at)
        let local = WorkspacePinLease(owner: owner, ownerGeneration: nil, acquiredAt: at)
        let other = WorkspacePinLease(
            owner: SessionID(rawValue: "ffffffff-bbbb-cccc-dddd-eeeeeeeeeeee"), ownerGeneration: 9,
            acquiredAt: at)
        #expect(pin.isFenced(by: newer))
        #expect(!newer.isFenced(by: pin))
        #expect(!pin.isFenced(by: local))
        #expect(!pin.isFenced(by: other))
    }
}

// MARK: - The shared guest gate transport

private actor Batches {
    private(set) var received: [[HydrangeaGateRawEvent]] = []
    func add(_ batch: [HydrangeaGateRawEvent]) { received.append(batch) }
}

// MARK: - The container control-plane bring-up

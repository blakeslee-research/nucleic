import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 P10's borrower-side placement (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.15): the node
/// feeds P7's pure ranking with its peers' presence cards and paths and the leases the session
/// already holds, and answers the grantors to offer to, best first.
@Suite("Workspace leases, P10: placement over the node's peers", .serialized, .timeLimit(.minutes(1)))
struct HydrangeaLeaseP9PlacementTests {
    static let projectUUID = UUID(uuidString: "C5000000-0000-4000-8000-000000000009")!
    static let project = ProjectDescriptor(
        projectID: .init(rawValue: "p"), name: "P", rootCommitSHA: "root", normalizedRemote: nil,
        defaultBranch: "main")
    let session = HydrangeaStandbySession(
        sessionID: LeaseNodeFixtures.session, projectID: "p", projectUUID: projectUUID)
    let spec = WorkspaceLeaseSpec(
        workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "session-vm")

    private func presence(
        _ name: String, leasable: Bool = true, power: HydrangeaPowerSource = .ac, alwaysOn: Bool = false
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: name, kind: .mac, canRunAgents: false, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 8, backends: [], projects: [Self.project],
            canCreateProjects: false, updatedAt: Date(timeIntervalSince1970: 0),
            decryptableProjectKeyGenerations: [.init(projectUUID: Self.projectUUID, generation: 1)],
            environmentProfile: .init(
                classes: [.init(
                    environmentClass: .linuxVM, nativeArches: ["arm64"], capacity: 4, inUse: 0,
                    leasable: leasable)],
                hostPressure: .init(memory: .low)),
            powerSource: power, alwaysOn: alwaysOn)
    }

    private func node(
        presences: [String: RunnerPresence], connected: Set<String>
    ) async throws -> (LeaseTestMesh, HydrangeaNode) {
        let mesh = try await LeaseTestMesh.make()
        let peers = presences.keys.sorted().map {
            MeshPeer(
                deviceID: $0, label: $0, kind: .mac, connected: connected.contains($0),
                transport: connected.contains($0) ? .lan : nil)
        }
        await mesh.node.setPeersForTesting(
            presence: presences, peers: HydrangeaPeerSnapshot(generationID: 1, sequence: 1, peers: peers))
        return (mesh, mesh.node)
    }

    @Test("The node ranks the peers that qualify: capable, on a direct path, steady power, holding the project")
    func ranksQualifiedPeers() async throws {
        let (mesh, node) = try await node(
            presences: [
                LeaseNodeFixtures.grantorID: presence("this host"),
                "desk-mac": presence("Desk Mac", alwaysOn: true),
                "studio": presence("Studio"),
                "laptop": presence("Laptop", power: .battery),
                "no-serve": presence("Old Mac", leasable: false),
                "away": presence("Away"),
            ],
            connected: [LeaseNodeFixtures.grantorID, "desk-mac", "studio", "laptop", "no-serve"])
        defer { Task { await mesh.stop() } }
        let candidates = await node.leaseGrantorCandidates(for: spec, session: session)
        // Always-on before AC alone; the battery laptop, the host that serves nothing, and the
        // one with no connection never qualify; this host is the owner.
        #expect(candidates == ["desk-mac", "studio"])
    }

    @Test("The host's own capability answer overrides the presumption, and the policy can turn leasing off")
    func hostCapabilitiesAndPolicy() async throws {
        let (mesh, node) = try await node(
            presences: [LeaseNodeFixtures.grantorID: presence("this host"), "a": presence("A"), "b": presence("B")],
            connected: [LeaseNodeFixtures.grantorID, "a", "b"])
        defer { Task { await mesh.stop() } }
        let onlyB: @Sendable (String) -> WireCapabilities? = { id in
            WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [], canServeLiveViews: true,
                canFollowLanes: true, canServeWorkspaceLeases: id == "b")
        }
        #expect(await node.leaseGrantorCandidates(for: spec, session: session, capabilities: onlyB) == ["b"])
        #expect(await node.leaseGrantorCandidates(
            for: spec, session: session, policy: .init(enabled: false)).isEmpty)
        #expect(await node.leaseGrantorCandidates(
            for: spec, session: session, policy: .init(allowedGrantors: ["a"])) == ["a"])
    }

    @Test("Peers rank by the pure table, and a warm guest for this session's workspace goes first")
    func aWarmGuestRanksFirst() async throws {
        let (mesh, node) = try await node(
            presences: [LeaseNodeFixtures.grantorID: presence("this host"), "a": presence("A"), "z": presence("Z")],
            connected: [LeaseNodeFixtures.grantorID, "a", "z"])
        defer { Task { await mesh.stop() } }
        #expect(await node.leaseGrantorCandidates(for: spec, session: session) == ["a", "z"])
        // The pure ranking prefers the peer already granting this session's logical workspace.
        let warm = HydrangeaLeasePlacement.Peer(
            standby: .init(
                deviceID: "z", presence: presence("Z"), directPath: true, rttMilliseconds: nil),
            capabilities: HydrangeaNode.presumedLeaseCapabilities(
                .init(deviceID: "z", presence: presence("Z"), directPath: true)),
            warmLogicalNames: ["session-vm"])
        let cold = HydrangeaLeasePlacement.Peer(
            standby: .init(
                deviceID: "a", presence: presence("A"), directPath: true, rttMilliseconds: nil),
            capabilities: HydrangeaNode.presumedLeaseCapabilities(
                .init(deviceID: "a", presence: presence("A"), directPath: true)))
        let ranked = HydrangeaLeasePlacement.rank(
            spec: spec, session: session, ownerDeviceID: "owner", ownerProject: Self.project,
            peers: [cold, warm]).map(\.deviceID)
        #expect(ranked == ["z", "a"])
    }
}

extension HydrangeaNode {
    func setPeersForTesting(presence: [String: RunnerPresence], peers: HydrangeaPeerSnapshot) {
        runnerPresenceByHost = presence
        peerSnapshot = peers
    }
}

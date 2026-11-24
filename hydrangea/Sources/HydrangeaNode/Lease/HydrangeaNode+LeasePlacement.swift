import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

// The borrower's side of placement (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §3.2, C5 P10): the
// pure ranking of P7 (`HydrangeaLeasePlacement`) fed with what only the node knows, the peers'
// presence cards and paths, and the leases this session already holds.

extension HydrangeaNode {
    /// The grantors a lease of `spec` for `session` may be offered to, best first. The borrower
    /// offers to the first and falls to the next on a refusal (the grantor's own admission is
    /// authoritative: presence may be up to the 2 s debounce stale).
    ///
    /// - Parameters:
    ///   - capabilities: a peer's advertised capabilities when the host knows them. Without them a
    ///     peer is taken to follow lanes when it is on a direct path, and to serve leases when its
    ///     card publishes a `leasable` class: a node publishes that only while it serves leases.
    ///     A peer that turns out not to serve them fails the open or refuses, and the next
    ///     candidate is asked.
    public func leaseGrantorCandidates(
        for spec: WorkspaceLeaseSpec, session: HydrangeaStandbySession,
        policy: HydrangeaLeasePlacement.Policy = HydrangeaLeasePlacement.Policy(),
        capabilities: (@Sendable (String) -> WireCapabilities?)? = nil
    ) async -> [String] {
        guard let inputs = await standbyElectionInputs() else { return [] }
        let ownerProject = inputs.ownerPresence?.projects.first {
            $0.projectID.rawValue == session.projectID
        }
        var warm: [String: Set<String>] = [:]
        for lease in await leaseBorrower?.heldLeases() ?? []
        where lease.local.owner == session.sessionID {
            warm[lease.grantorDeviceID, default: []].insert(lease.local.workspace.name)
        }
        // T3 backstop (tenancy plan §7.1.2 table F): this node never borrows from a guest pin,
        // whatever its card publishes. The election inputs already leave guests out; this list is
        // checked on its own so a change there cannot open it.
        let guests = await guestPinIDs()
        let peers = inputs.peers.filter { !guests.contains($0.deviceID) }.map { peer in
            HydrangeaLeasePlacement.Peer(
                standby: peer,
                capabilities: capabilities?(peer.deviceID) ?? Self.presumedLeaseCapabilities(peer),
                warmLogicalNames: warm[peer.deviceID] ?? [])
        }
        return HydrangeaLeasePlacement.rank(
            spec: spec, session: session, ownerDeviceID: inputs.localDeviceID,
            ownerProject: ownerProject, peers: peers, policy: policy
        ).map(\.deviceID)
    }

    static func presumedLeaseCapabilities(_ peer: HydrangeaStandbyElection.Peer) -> WireCapabilities {
        let leasable = peer.presence.environmentProfile?.classes.contains { $0.leasable } ?? false
        return WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canServeLiveViews: leasable,
            canFollowLanes: peer.directPath, canServeWorkspaceLeases: leasable)
    }
}

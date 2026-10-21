import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// C5 §3: qualification precedes ranking; admission on the grantor remains authoritative.
public enum HydrangeaLeasePlacement {
    public struct Policy: Sendable {
        public var enabled: Bool
        public var allowedGrantors: Set<String>?
        public init(enabled: Bool = true, allowedGrantors: Set<String>? = nil) {
            self.enabled = enabled
            self.allowedGrantors = allowedGrantors
        }
    }

    public struct Peer: Sendable {
        public var standby: HydrangeaStandbyElection.Peer
        public var capabilities: WireCapabilities
        /// Logical workspaces already granted to this session, folded from held leases.
        public var warmLogicalNames: Set<String>
        public init(
            standby: HydrangeaStandbyElection.Peer, capabilities: WireCapabilities,
            warmLogicalNames: Set<String> = []
        ) {
            self.standby = standby
            self.capabilities = capabilities
            self.warmLogicalNames = warmLogicalNames
        }
    }

    public struct Choice: Sendable, Equatable {
        public let deviceID: String
        public let architecture: String
        public let emulated: Bool
    }

    public static func rank(
        spec: WorkspaceLeaseSpec, session: HydrangeaStandbySession, ownerDeviceID: String,
        ownerProject: ProjectDescriptor?, peers: [Peer], policy: Policy = Policy()
    ) -> [Choice] {
        guard policy.enabled, let kind = WorkspaceClass(rawValue: spec.workspaceClass),
            let environment = kind.environmentClass else { return [] }
        let qualified: [(peer: Peer, choice: Choice)] = peers.compactMap { peer in
            let p = peer.standby
            guard policy.allowedGrantors.map({ $0.contains(p.deviceID) }) ?? true,
                HydrangeaStandbyElection.misses(
                    p, session: session, ownerDeviceID: ownerDeviceID,
                    ownerProject: ownerProject).filter({ $0 != .cannotOwnSessions }).isEmpty,
                peer.capabilities.canServeWorkspaceLeases, peer.capabilities.canFollowLanes,
                let profile = p.presence.environmentProfile,
                let capacity = profile.capacity(for: environment), capacity.leasable
            else { return nil }
            if let slots = capacity.freeSlots {
                guard slots > 0 else { return nil }
            } else if (profile.hostPressure?.memory ?? .low) >= .high
                || (profile.hostPressure?.cpu ?? .low) >= .high {
                return nil
            }
            let native = spec.architectures.first { capacity.nativeArches.contains($0) }
            let emulated = spec.allowsEmulation
                ? spec.architectures.first { capacity.emulatedArches.contains($0) } : nil
            guard let architecture = native ?? emulated else { return nil }
            return (peer, Choice(deviceID: p.deviceID, architecture: architecture,
                                 emulated: native == nil))
        }
        return qualified.sorted { a, b in
            let aw = a.peer.warmLogicalNames.contains(spec.logicalName)
            let bw = b.peer.warmLogicalNames.contains(spec.logicalName)
            if aw != bw { return aw }
            if a.choice.emulated != b.choice.emulated { return !a.choice.emulated }
            let ap = a.peer.standby, bp = b.peer.standby
            let ar = ap.rttMilliseconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let br = bp.rttMilliseconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            if ar != br { return (ar ?? .infinity) < (br ?? .infinity) }
            if ap.presence.alwaysOn != bp.presence.alwaysOn { return ap.presence.alwaysOn }
            let al = MeshDispatchScorer.effectiveLoad(ap.presence, demand: [environment])
            let bl = MeshDispatchScorer.effectiveLoad(bp.presence, demand: [environment])
            if al != bl { return al < bl }
            return ap.deviceID < bp.deviceID
        }.map(\.choice)
    }
}

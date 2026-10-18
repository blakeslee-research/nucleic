import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing
@testable import HydrangeaNode

@Suite struct HydrangeaLeasePlacementTests {
    typealias P = HydrangeaLeasePlacement
    static let projectID = UUID(uuidString: "C5000000-0000-4000-8000-000000000007")!
    static let project = ProjectDescriptor(projectID: .init(rawValue: "p"), name: "P",
        rootCommitSHA: "root", normalizedRemote: nil, defaultBranch: "main")
    let session = HydrangeaStandbySession(sessionID: .init(rawValue: "s"), projectID: "p", projectUUID: projectID)
    let spec = WorkspaceLeaseSpec(workspaceClass: "linuxVM", architectures: ["arm64"],
                                  allowsEmulation: true, logicalName: "guest")
    func peer(_ id: String, warm: Bool = false, emulated: Bool = false, rtt: Double? = 10,
              alwaysOn: Bool = false, active: Int = 0, follow: Bool = true, serve: Bool = true,
              direct: Bool = true, leasable: Bool = true, slots: Int = 4,
              power: HydrangeaPowerSource = .ac, key: Bool = true, holds: Bool = true,
              pressure: HostPressure.Level = .low, fixedCapacity: Bool = true) -> P.Peer {
        let presence = RunnerPresence(hostName: id, kind: .mac, canRunAgents: false,
            acceptsMeshDispatch: true, activeSessionCount: active, maxConcurrent: 8,
            backends: [], projects: holds ? [Self.project] : [], canCreateProjects: false,
            updatedAt: Date(timeIntervalSince1970: 0),
            decryptableProjectKeyGenerations: key ? [.init(projectUUID: Self.projectID, generation: 1)] : [],
            environmentProfile: .init(classes: [.init(environmentClass: .linuxVM,
                nativeArches: emulated ? [] : ["arm64"], emulatedArches: emulated ? ["arm64"] : [],
                capacity: fixedCapacity ? slots : nil, inUse: 0, leasable: leasable)],
                hostPressure: .init(memory: pressure)), powerSource: power, alwaysOn: alwaysOn)
        return .init(standby: .init(deviceID: id, presence: presence, directPath: direct,
                                   rttMilliseconds: rtt),
                     capabilities: WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [],
                                                    canFollowLanes: follow, canServeWorkspaceLeases: serve),
                     warmLogicalNames: warm ? ["guest"] : [])
    }
    func rank(_ peers: [P.Peer], policy: P.Policy = .init()) -> [String] {
        P.rank(spec: spec, session: session, ownerDeviceID: "owner", ownerProject: Self.project,
               peers: peers, policy: policy).map(\.deviceID)
    }
    @Test func pinnedScoringTable() {
        // Literal expected order is the scoring fixture; permutations must yield the same table.
        let peers = [peer("warm", warm: true, emulated: true, rtt: 100),
                     peer("native", rtt: 1), peer("always", alwaysOn: true),
                     peer("idle"), peer("busy", active: 7), peer("z-tie"), peer("a-tie"),
                     peer("unmeasured", rtt: nil), peer("emulated", emulated: true, rtt: 0),
                     peer("no-lanes", follow: false)]
        let fixture = ["warm", "native", "always", "a-tie", "idle", "z-tie", "busy", "unmeasured", "emulated"]
        #expect(rank(peers) == fixture)
        #expect(rank(peers.reversed()) == fixture)
        #expect(rank(Array(peers.dropFirst()) + [peers[0]]) == fixture)
    }
    @Test func filtersAndPolicy() {
        let rejected = [peer("owner"), peer("relay", direct: false), peer("off", leasable: false),
                        peer("full", slots: 0), peer("battery", power: .battery),
                        peer("keyless", key: false), peer("no-project", holds: false),
                        peer("pressure", pressure: .critical, fixedCapacity: false),
                        peer("no-follow", follow: false), peer("no-serve", serve: false)]
        #expect(rank(rejected).isEmpty)
        #expect(rank([peer("ok")]) == ["ok"], "serve-only nodes need not run agents")
        #expect(rank([peer("ok")], policy: .init(enabled: false)).isEmpty)
        #expect(rank([peer("a"), peer("b")], policy: .init(allowedGrantors: ["b"])) == ["b"])
    }
}

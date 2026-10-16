import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// R15, lock authority (docs/AGENT_EVACUATION.md R15; HYDRANGEA_SHARDING §17.3, §17.5). A departing
/// authority stops granting and hands over; exactly one other host succeeds it, and claims once.
@Suite struct HydrangeaLockAuthorityHandoverTests {
    typealias Succession = HydrangeaLockSuccession
    private static let departing = HydrangeaDeparture(
        reason: .lowBattery, deadline: Date(timeIntervalSince1970: 1_800_000_900),
        evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"))

    private static func card(
        _ name: String, departing: Bool = false, canRun: Bool = true,
        powerSource: HydrangeaPowerSource? = nil, bucket: HydrangeaBatteryBucket? = nil,
        strain: [HydrangeaHostStrain] = []
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: name, kind: .mac, canRunAgents: canRun, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [],
            updatedAt: Date(timeIntervalSince1970: 0), powerSource: powerSource,
            batteryBucket: bucket, hostStrain: strain, departing: departing ? Self.departing : nil)
    }

    // MARK: Who succeeds

    @Test func theLowestEligibleHostSucceeds() {
        let presence = [
            "a": Self.card("a", departing: true), "b": Self.card("b"), "c": Self.card("c"),
        ]
        #expect(Succession.successor(
            of: "a", selfHostID: "c", presence: presence, connected: ["b"]) == "b")
        #expect(Succession.successor(
            of: "a", selfHostID: "b", presence: presence, connected: ["c"]) == "b")
    }

    @Test func aHostThatCannotCarryTheAuthorityIsPassedOver() {
        let presence = [
            "a": Self.card("a", departing: true),
            "b": Self.card("b", departing: true),  // leaving too: office-outage
            "c": Self.card("c", canRun: false),  // a phone
            "d": Self.card("d", powerSource: .battery, bucket: .low),
            "e": Self.card("e", strain: [.thermalSerious]),
            "f": Self.card("f"),
            "g": Self.card("g"),
        ]
        #expect(Succession.successor(
            of: "a", selfHostID: "g", presence: presence, connected: ["b", "c", "d", "e", "f"])
            == "f")
        // A host that is not connected cannot succeed, however low its ID.
        #expect(Succession.successor(
            of: "a", selfHostID: "g", presence: presence, connected: ["b", "c", "d", "e"]) == "g")
        // Nobody left.
        #expect(Succession.successor(
            of: "a", selfHostID: nil, presence: ["a": Self.card("a", departing: true)],
            connected: []) == nil)
    }

    @Test func everyHostAgreesOnTheSameSingleSuccessor() {
        let ids = ["a", "b", "c", "d"]
        var presence = Dictionary(uniqueKeysWithValues: ids.map { ($0, Self.card($0)) })
        presence["a"] = Self.card("a", departing: true)
        var successors: Set<String> = []
        var claimants: [String] = []
        for me in ids where me != "a" {
            let connected = Set(ids).subtracting(["a", me])
            let successor = Succession.successor(
                of: "a", selfHostID: me, presence: presence, connected: connected)
            successors.insert(successor ?? "none")
            if successor == me { claimants.append(me) }
        }
        #expect(successors == ["b"])
        #expect(claimants == ["b"])
    }

    // MARK: Who drops the departing host

    private func node(selfID: String) -> HydrangeaNode {
        let delegate = ScriptedEvacuationDelegate(now: { Date() })
        return makeEvacuationTestNode(
            hostID: selfID, hostName: selfID, delegate: delegate, clock: .continuous,
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("handover-\(UUID().uuidString)", isDirectory: true))
    }

    private func seed(_ node: HydrangeaNode, _ presence: [String: RunnerPresence]) async {
        await node.seedRunnerPresence(presence)
    }

    @Test func onlyTheSuccessorDropsADepartedAuthorityFromItsRoster() async {
        let presence = [
            "a": Self.card("a", departing: true), "b": Self.card("b"), "c": Self.card("c"),
        ]
        let b = node(selfID: "b")
        let c = node(selfID: "c")
        await seed(b, presence)
        await seed(c, presence)
        // `a` has gone: it is not connected. `b` and `c` still see each other.
        let dropped = await HydrangeaNode.$lockHandoverConnectedOverride.withValue(["b", "c"]) {
            (await b.departingLockAuthoritiesWeSucceed(), await c.departingLockAuthoritiesWeSucceed())
        }
        #expect(dropped.0 == ["a"])
        // The non-successor keeps routing to the old stamp, so two hosts cannot both arbitrate.
        #expect(dropped.1.isEmpty)
    }

    @Test func aHostIsNotDroppedWhileItIsStillConnected() async {
        let presence = ["a": Self.card("a", departing: true), "b": Self.card("b")]
        let b = node(selfID: "b")
        await seed(b, presence)
        let dropped = await HydrangeaNode.$lockHandoverConnectedOverride.withValue(["a"]) {
            await b.departingLockAuthoritiesWeSucceed()
        }
        #expect(dropped.isEmpty)
    }

    @Test func aHostWithoutADepartureNoticeIsNeverDropped() async {
        let presence = ["a": Self.card("a"), "b": Self.card("b")]
        let b = node(selfID: "b")
        await seed(b, presence)
        let dropped = await HydrangeaNode.$lockHandoverConnectedOverride.withValue([]) {
            await b.departingLockAuthoritiesWeSucceed()
        }
        #expect(dropped.isEmpty)
    }

    @Test func aPeerCannotSetAnotherHostsDeparture() async {
        // `a`'s card arrives, but through `c`: its origin is not `a` itself (R8, R17).
        let b = node(selfID: "b")
        await b.seedRunnerPresence(["b": Self.card("b")])
        let relayed = WireCast(
            originHostID: "c", channel: MeshCastChannel.runnerPresence, castSeq: 1, mode: .state,
            key: "a", typeID: RunnerPresence.typeID,
            payload: Self.card("a", departing: true).encodedCastPayload() ?? Data(),
            sentAt: Date(timeIntervalSince1970: 0))
        _ = await b.ingestRunnerPresence(.live([relayed]))
        // The card is folded (a scorer would see it), but it is not `a`'s own.
        #expect(await b.runnerPresenceByHost["a"]?.departing != nil)
        #expect(await b.runnerPresenceOriginByHost["a"] == "c")
        let dropped = await HydrangeaNode.$lockHandoverConnectedOverride.withValue([]) {
            await b.departingLockAuthoritiesWeSucceed()
        }
        #expect(dropped.isEmpty)
    }

    // MARK: Stop granting

    @Test func aClosingProjectAnswersCancelledAndBlocked() async {
        let b = node(selfID: "b")
        await b.activateLockAuthority()
        let project = UUID()
        let request = HydrangeaLockRequest(
            requestID: "r", projectUUID: project, domainRef: "main", sessionID: "remote",
            paths: ["Sources"], requiredHeads: nil)
        await b.closeLockAuthority(for: project)
        #expect(await b.lockAuthorityIsClosing(for: project))
        #expect(await b.lockAcquire(request, from: "peer") == .cancelled)
        #expect(await b.lockWouldBlock(request, from: "peer"))
        // Another project is untouched.
        #expect(!(await b.lockAuthorityIsClosing(for: UUID())))
        // Reopening (the departure ended) lets it arbitrate again.
        await b.reopenLockAuthority()
        #expect(!(await b.lockAuthorityIsClosing(for: project)))
    }

    // MARK: The successor's claim

    private func context(_ project: UUID, isControlled: Bool = true) -> HydrangeaLockContext {
        HydrangeaLockContext(
            project: HydrangeaLockProjectContext(
                uuid: project, rootPath: "/tmp/\(project.uuidString)", defaultBranch: "main",
                isNucleicControlled: isControlled, resolvedTrunkPath: nil),
            sessions: [])
    }

    private actor Claims {
        private(set) var projects: [UUID] = []
        private(set) var hosts: [String] = []
        func note(_ project: UUID, by host: String = "?") {
            projects.append(project)
            hosts.append(host)
        }
    }

    private func successorNode(
        selfID: String = "b", contexts: [HydrangeaLockContext]
    ) async -> (HydrangeaNode, NodeTestDurabilityDataSource) {
        let data = NodeTestDurabilityDataSource()
        await data.stage(lockContexts: contexts)
        var delegates = HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(), durability: data, dispatch: nil)
        delegates.evacuation = ScriptedEvacuationDelegate(now: { Date() })
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
        dependencies.ownerDeviceIDProvider = HydrangeaOwnerDeviceIDProvider()
        dependencies.ownerDeviceIDProvider.install(selfID)
        let node = HydrangeaNode(
            uncheckedForTesting: HydrangeaNode.Configuration(
                hostName: selfID, selfKind: .mac,
                transports: TransportSelection(enabled: [], directPathEnabled: false),
                inboundPairingPolicy: .requireApproval,
                durabilityStoreRoot: FileManager.default.temporaryDirectory
                    .appendingPathComponent("claim-\(UUID().uuidString)", isDirectory: true),
                profile: .headless),
            delegates: delegates, serverDependencies: dependencies)
        await node.activateLockAuthority()
        await node.seedRunnerPresence([
            "a": Self.card("a", departing: true), "b": Self.card("b"), "c": Self.card("c"),
        ])
        return (node, data)
    }

    @Test func theSuccessorClaimsEachDepartedProjectExactlyOnce() async {
        let stamped = UUID()
        let others = UUID()
        let uncontrolled = UUID()
        let (b, _) = await successorNode(contexts: [
            context(stamped), context(others), context(uncontrolled, isControlled: false),
        ])
        let claims = Claims()
        for _ in 0..<3 {
            await HydrangeaNode.$lockHandoverConnectedOverride.withValue(["c"]) {
                await HydrangeaNode.$lockChainStampOverride.withValue({ project in
                    // `others` is stamped by a live host; the uncontrolled project has no chain.
                    project == others ? "c" : (project == uncontrolled ? nil : "a")
                }) {
                    await HydrangeaNode.$lockAuthorityClaimOperation.withValue({ _, project, domain in
                        #expect(domain == "main")
                        await claims.note(project.uuid)
                    }) { await b.reconsiderDepartedLockAuthorities() }
                }
            }
        }
        // `stamped` is `a`'s chain: claimed, once. `others` belongs to a live host, and the
        // uncontrolled project has no lock domains.
        let claimed = await claims.projects
        #expect(claimed.contains(stamped))
        #expect(claimed.filter { $0 == stamped }.count == 1)
        #expect(!claimed.contains(others))
        #expect(!claimed.contains(uncontrolled))
    }

    @Test func aNonSuccessorNeverClaimsSoOnlyOneHostArbitrates() async {
        let stamped = UUID()
        let (b, _) = await successorNode(selfID: "b", contexts: [context(stamped)])
        let (c, _) = await successorNode(selfID: "c", contexts: [context(stamped)])
        let claims = Claims()
        // `a` is gone. Each host sees the other connected. `b` is the lowest eligible host, so
        // `b` succeeds and `c` does not, however often either looks.
        for _ in 0..<2 {
            await HydrangeaNode.$lockChainStampOverride.withValue({ _ in "a" }) {
                await HydrangeaNode.$lockAuthorityClaimOperation.withValue({ node, project, _ in
                    await claims.note(project.uuid, by: node.configuration.hostName)
                }) {
                    await HydrangeaNode.$lockHandoverConnectedOverride.withValue(["b"]) {
                        await c.reconsiderDepartedLockAuthorities()
                        #expect(await c.departingLockAuthoritiesWeSucceed().isEmpty)
                    }
                    await HydrangeaNode.$lockHandoverConnectedOverride.withValue(["c"]) {
                        await b.reconsiderDepartedLockAuthorities()
                    }
                }
            }
        }
        #expect(await claims.hosts == ["b"])
        #expect(await claims.projects == [stamped])
    }

    @Test func nothingIsClaimedWhileTheDepartingHostIsStillConnected() async {
        let stamped = UUID()
        let (b, _) = await successorNode(contexts: [context(stamped)])
        let claims = Claims()
        await HydrangeaNode.$lockHandoverConnectedOverride.withValue(["a", "c"]) {
            await HydrangeaNode.$lockChainStampOverride.withValue({ _ in "a" }) {
                await HydrangeaNode.$lockAuthorityClaimOperation.withValue({ _, project, _ in
                    await claims.note(project.uuid)
                }) { await b.reconsiderDepartedLockAuthorities() }
            }
        }
        #expect(await claims.projects.isEmpty)
    }
}

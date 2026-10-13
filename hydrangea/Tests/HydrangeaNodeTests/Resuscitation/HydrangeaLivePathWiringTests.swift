import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaTransfer
@testable import HydrangeaMesh
@testable import HydrangeaNode

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: Double) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Platform plan B4/B3 production wiring: the node's sample source reads the committed transport
/// manager's hub and the presence cards' power, and a host that published `departing` refuses
/// inbound transfers.
@Suite("HydrangeaNode live path samples and departing refusal")
struct HydrangeaLivePathWiringTests {
    private func card(power: HydrangeaPowerSource?, departing: HydrangeaDeparture? = nil)
        -> RunnerPresence
    {
        RunnerPresence(
            hostName: "h", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [],
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
            powerSource: power, departing: departing)
    }

    private func cast(_ host: String, _ seq: UInt64, _ presence: RunnerPresence) -> WireCast {
        WireCast(
            originHostID: host, channel: MeshCastChannel.runnerPresence, castSeq: seq,
            mode: .state, key: host, typeID: RunnerPresence.typeID,
            payload: presence.encodedCastPayload()!,
            sentAt: Date(timeIntervalSince1970: 1_704_164_645))
    }

    private func startedNode(
        _ runtime: NodeTestRuntime
    ) async -> HydrangeaNode {
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        return node
    }

    /// A full qualification window of fake pongs, 0.4 ms each, one every 100 ms.
    private func pongs(into hub: PathHeartbeatHub, seconds: Double) async {
        let clock = FakeClock()
        let sampler = PathHeartbeatSampler(
            deviceID: "owner", hub: hub, now: { clock.now() }, sendPing: {})
        for _ in 0..<Int(seconds * 10) {
            await sampler.tick()
            sampler.pong(rtt: .microseconds(400))
            clock.advance(0.1)
        }
    }

    @Test func aQualifiedPathReachesTheSubSecondTierThroughTheNodeSource() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = NodeTestRuntime(ownerDeviceIDProvider: provider)
        let node = await startedNode(runtime)
        let localID = try #require(provider.value())
        let client = runtime.client(generation: 1)
        await client.emitCast(
            .live([cast(localID, 1, card(power: .ac)), cast("owner", 2, card(power: .ac))]),
            from: "owner")
        while await node.runnerPresenceByHost["owner"] == nil { await Task.yield() }

        let server = try #require(await node.currentCommittedServer())
        server.transports.pathHeartbeats.setDirect("owner", true)
        await pongs(into: server.transports.pathHeartbeats, seconds: 61)

        let evidence = await HydrangeaNodePathSampleSource(node: node).drain()
        let path = try #require(evidence.first { $0.peerDeviceID == "owner" })
        #expect(path.direct)
        #expect(path.localPower == .ac)
        #expect(path.peerPower == .ac)
        #expect(path.samples.count >= 600)

        var qualifier = HydrangeaPathQualifier(parameters: .init())
        qualifier.ingest(path)
        #expect(qualifier.isQualified)
        await node.stop()
    }

    @Test func aPeerWithoutKnownACPowerNeverQualifiesThroughTheNodeSource() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = NodeTestRuntime(ownerDeviceIDProvider: provider)
        let node = await startedNode(runtime)
        let localID = try #require(provider.value())
        await runtime.client(generation: 1).emitCast(
            .live([cast(localID, 1, card(power: .ac)), cast("owner", 2, card(power: .battery))]),
            from: "owner")
        while await node.runnerPresenceByHost["owner"] == nil { await Task.yield() }
        let server = try #require(await node.currentCommittedServer())
        server.transports.pathHeartbeats.setDirect("owner", true)
        await pongs(into: server.transports.pathHeartbeats, seconds: 61)

        let path = try #require(
            await HydrangeaNodePathSampleSource(node: node).drain().first)
        var qualifier = HydrangeaPathQualifier(parameters: .init())
        qualifier.ingest(path)
        #expect(!qualifier.isQualified)
        await node.stop()
    }

    @Test func theSourceIsEmptyWhileNoServerIsCommitted() async {
        let runtime = NodeTestRuntime()
        let node = runtime.makeNode(enabled: [.lan])
        #expect(await HydrangeaNodePathSampleSource(node: node).drain().isEmpty)
    }

    @Test func aHostWhoseOwnCardSaysDepartingRefusesInboundTransfers() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let runtime = NodeTestRuntime(ownerDeviceIDProvider: provider)
        let node = await startedNode(runtime)
        let localID = try #require(provider.value())
        let leaving = HydrangeaDeparture(
            reason: HydrangeaDepartureReason(rawValue: "battery"),
            deadline: Date(timeIntervalSince1970: 1_800_000_900),
            evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"))
        await runtime.client(generation: 1).emitCast(
            .live([cast(localID, 1, card(power: .battery, departing: leaving))]),
            from: "owner")
        while await node.runnerPresenceByHost[localID]?.departing == nil { await Task.yield() }

        let offer = TransferOffer(
            transferID: "t-departing",
            record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s"), backend: .claudeCode, backendSessionID: nil,
                title: "t", branch: "nucleic/t", baseSHA: "b", model: nil, effort: nil,
                lastSeq: 1, createdAt: Date()),
            project: ProjectDescriptor(
                projectID: ProjectID(rawValue: "p"), name: "p", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [],
            backendPayloadItems: [])
        let replies = await node.receiveTransferOffer(offer, from: "owner")
        guard case .transferReject(let rejection) = replies.first else {
            Issue.record("expected reject"); return
        }
        #expect(rejection.reason == TransferRejectReason.departing)
        await node.stop()
    }
}

import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The host routing requirements (C1 X1: the `.vm` provider, the macOS base pipeline's inputs and
/// the C3 A5 gate-record seam), their defaults, and the record stream through the guest transport.
@Suite("Workspace host routing and gate records (C1 X1, A5 seam)")
struct WorkspaceHostRoutingTests {
    private struct NoDelegate: WorkspaceHostDelegate {}

    private static let resolver = HydrangeaGateResolverRecord(
        afterSeq: 3, qname: "example.com", qtype: 1, cnameChain: [], addresses: ["93.184.215.14"],
        ttlSeconds: 60, rcode: 0)
    private static let binding = HydrangeaGateBindingRecord(
        containerID: "box", execID: "e1", cgroupID: 9, subjectID: 7)
    private static let event = HydrangeaGateRawEvent(
        seq: 4, subjectID: 7, cgroupID: 9, dropped: 0, pid: 42, kind: .connect, action: .observed,
        aux: 0, comm: "curl", path: "93.184.215.14:443")

    /// Every required member and nothing else.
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

    /// A guest dialer with only the event stream, so its records take the events-only default.
    private struct Dialer: HydrangeaGateGuestDialer {
        func applyGatePolicy(_ policy: HydrangeaGateWirePolicy) async throws
            -> HydrangeaGateApplyResult
        {
            HydrangeaGateApplyResult(supported: true, registeredSubjects: 0, mode: "observe")
        }
        func streamGateEvents(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void)
            async throws
        {
            await onBatch([WorkspaceHostRoutingTests.event])
        }
    }

    private struct RecordingDialer: HydrangeaGateGuestDialer {
        let records: [HydrangeaGateStreamRecord]
        func applyGatePolicy(_ policy: HydrangeaGateWirePolicy) async throws
            -> HydrangeaGateApplyResult
        {
            HydrangeaGateApplyResult(supported: true, registeredSubjects: 0, mode: "observe")
        }
        func streamGateEvents(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void)
            async throws
        {
            Issue.record("the record stream must not fall back to events")
        }
        func streamGateRecords(
            onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void
        ) async throws {
            for record in records { await onRecords([record]) }
        }
    }

    /// A host that serves one container's gate by logical name.
    private struct GatedHost: WorkspaceHost {
        let transport: any HydrangeaGateTransport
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
        func gateTransport(_ families: WorkspaceFamilies, name: String) async
            -> (any HydrangeaGateTransport)?
        {
            families.contains(.containers) && name == "box" ? transport : nil
        }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [HydrangeaGateStreamRecord] = []
        func append(_ more: [HydrangeaGateStreamRecord]) { lock.withLock { records += more } }
        var all: [HydrangeaGateStreamRecord] { lock.withLock { records } }
    }

    @Test("the routing defaults serve nothing")
    func defaults() async throws {
        let host = BareHost()
        #expect(host.vmExecProvider() == nil)
        #expect(host.macOSBaseImageBranding == nil)
        #expect(host.macOSBaseImageHost(.vms) == nil)
        #expect(host.baseImageProvisioner(.all) == nil)
        #expect(await host.gateTransport(.containers, name: "box") == nil)
        let served = try await host.gateRecords(.containers, name: "box") { _ in
            Issue.record("a host with no transport delivers nothing")
        }
        #expect(!served)
    }

    @Test("a dialer without records streams its event batches as records")
    func eventsOnlyDialer() async throws {
        let transport = HydrangeaGateGuestTransport(dialer: Dialer(), generationID: "g1")
        let collected = Collected()
        try await transport.records { collected.append($0) }
        #expect(collected.all == [.events([Self.event])])
    }

    @Test("the guest transport forwards the record stream in order, through the host")
    func recordsThroughHost() async throws {
        let stream: [HydrangeaGateStreamRecord] = [
            .binding(Self.binding), .resolver(Self.resolver), .events([Self.event]),
        ]
        let host = GatedHost(
            transport: HydrangeaGateGuestTransport(
                dialer: RecordingDialer(records: stream), generationID: "g1"))
        let collected = Collected()
        let served = try await host.gateRecords(.containers, name: "box") { collected.append($0) }
        #expect(served)
        #expect(collected.all == stream)
        let vmFamily = try await host.gateRecords(.vms, name: "box") { _ in }
        let otherName = try await host.gateRecords(.containers, name: "other") { _ in }
        #expect(!vmFamily)
        #expect(!otherName)
    }
}

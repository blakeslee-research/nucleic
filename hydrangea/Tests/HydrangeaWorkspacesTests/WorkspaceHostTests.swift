import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The host a product builds its workspace managers from (C1 D5): one live policy provider, one
/// delegate for both managers (the VM eviction ranking folded in), and the container ports.
@Suite("Workspace host (C1 D5)")
struct WorkspaceHostTests {
    private final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T
        init(_ value: T) { storage = value }
        var value: T {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
    }

    /// A delegate that only hears removals: the folded VM requirements keep their defaults.
    private struct RemovalOnly: WorkspaceHostDelegate {
        let removed: Box<[String]>
        func sharedWorkspaceRemoved(_ logicalName: String) async { removed.value.append(logicalName) }
    }

    /// A delegate whose ranking arrives after construction, the way a product binds a ranking that
    /// needs state the managers are built before.
    private final class LateRanking: WorkspaceHostDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var ranking: (@Sendable ([String]) async -> [String])?
        func bind(_ ranking: @escaping @Sendable ([String]) async -> [String]) {
            lock.withLock { self.ranking = ranking }
        }
        var ranksEvictableVMs: Bool { lock.withLock { ranking != nil } }
        func rankEvictableVMs(_ occupying: [String]) async -> [String] {
            guard let ranking = lock.withLock({ ranking }) else { return [] }
            return await ranking(occupying)
        }
    }

    private struct Attachment: ContainerGateAttachment {
        let started: Box<[String]>
        func containerStarted(_ spec: ContainerSpec, physicalName: String) async {
            started.value.append("\(spec.name)=\(physicalName)")
        }
    }

    private struct TestHost: WorkspaceHost {
        let policy: Box<WorkspacePolicy>
        let delegate: any WorkspaceHostDelegate
        let started: Box<[String]>
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "-dev", nonReleaseSuffixes: ["-dev"])
        }
        func currentPolicy() -> WorkspacePolicy { policy.value }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(
                relayedSockets: [
                    .init(name: WorkspaceGuestContract.controlSocketName, guestPath: "/run/acme/c.sock",
                          bridgePort: 7000),
                ],
                controlBridgeGuestPath: "/opt/acme/bridge.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
        func gateAttachment(for engine: any ContainerWorkspaceEngine) -> (any ContainerGateAttachment)? {
            engine.kind == "test.gated" ? Attachment(started: started) : nil
        }
    }

    /// An inert engine; only its kind matters to the host.
    private struct InertEngine: ContainerWorkspaceEngine {
        let kind: WorkspaceEngineKind
        func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
        func reconcileDisk(keep: WorkspaceKeepSet) async {}
        func reclaimMemoryNow() async {}
        func stopAllForRelocation() async {}
        func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
            WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 0)
        }
        func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
            throw CancellationError()
        }
        func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
            async -> (exitCode: Int32, output: String)?
        { nil }
        func stop(name: String) async {}
        func restart(name: String) async -> Bool { true }
        func remove(name: String) async -> Bool { true }
        func isRunning(_ name: String) async -> Bool { false }
        func containerExists(_ name: String) async -> Bool { false }
        func list() async -> [String] { [] }
        func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
        func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
        func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
        func resetNetwork() async {}
        func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
            WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
        }
        func removeDefaultRootfs() async {}
        func prefetchDefaultImage() async {}
        func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
    }

    @Test("the policy provider reads the host's policy at each call")
    func policyIsLive() {
        let policy = Box(WorkspacePolicy())
        let host = TestHost(
            policy: policy, delegate: RemovalOnly(removed: Box([])), started: Box([]))
        let provider = host.policyProvider
        #expect(provider().lifecycle.defaultIdleTimeout == WorkspacePolicy().lifecycle.defaultIdleTimeout)
        policy.value.lifecycle.defaultIdleTimeout = 42
        policy.value.capacity.maxConcurrentVMs = 7
        #expect(provider().lifecycle.defaultIdleTimeout == 42)
        #expect(provider().capacity.maxConcurrentVMs == 7)
    }

    @Test("a delegate that does not rank never evicts, and still hears removals")
    func defaultDelegateDoesNotRank() async {
        let removed = Box<[String]>([])
        let delegate: any WorkspaceHostDelegate = RemovalOnly(removed: removed)
        #expect(!delegate.ranksEvictableVMs)
        #expect(await delegate.rankEvictableVMs(["a", "b"]) == [])
        await delegate.sharedWorkspaceRemoved("control")
        #expect(removed.value == ["control"])
    }

    @Test("a ranking bound after construction comes into force")
    func lateBoundRanking() async {
        let delegate = LateRanking()
        #expect(!delegate.ranksEvictableVMs)
        delegate.bind { names in names.filter { $0.hasSuffix("-done") }.reversed() }
        #expect(delegate.ranksEvictableVMs)
        #expect(await delegate.rankEvictableVMs(["a-done", "b", "c-done"]) == ["c-done", "a-done"])
    }

    @Test("the host attaches its gate only on the engines it gates")
    func gatePerEngine() async throws {
        let started = Box<[String]>([])
        let host = TestHost(
            policy: Box(WorkspacePolicy()), delegate: RemovalOnly(removed: Box([])), started: started)
        #expect(host.gateAttachment(for: InertEngine(kind: "test.plain")) == nil)
        let gate = try #require(host.gateAttachment(for: InertEngine(kind: "test.gated")))
        let spec = ContainerSpec(
            name: "box", image: "image", mounts: [], workdir: "/", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/w")
        await gate.containerStarted(spec, physicalName: "box-1")
        #expect(started.value == ["box=box-1"])
        #expect(host.naming.sessionContainer(for: SessionID(rawValue: UUID().uuidString)).hasPrefix("acme-"))
        #expect(host.guestContract.control?.bridgePort == 7000)
    }
}

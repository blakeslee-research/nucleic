import Foundation
import HydrangeaTestSupport
import Testing

@testable import NucleicCore

/// Platform plan A2, "thread the host in": the backends are constructed with the composed
/// `NucleicRuntimeHost`, the host is built over the factory's shared `ApprovalServerRegistry`, and a
/// backend reaches the lock system through the host's edit-gate port, which in the app is the very
/// coordinator it was built with.
@MainActor
@Suite("Backend host threading", .serialized, .isolatedContainerSettings)
struct NucleicBackendHostThreadingTests {
    private let session = SessionID(rawValue: "thread-session")

    // MARK: resolveBackendEditGate

    @Test func theHostsGateWinsOverTheCoordinatorTheBackendWasBuiltWith() {
        let coordinator = ConflictCoordinator()
        let hostGate = FakeEditGate()
        let resolved = resolveBackendEditGate(
            host: FakeRuntimeHost(gate: hostGate), coordinator: coordinator)
        #expect((resolved as? FakeEditGate) === hostGate)
    }

    @Test func aHostWithNoGateDoesNotStripTheCoordinator() {
        let coordinator = ConflictCoordinator()
        let resolved = resolveBackendEditGate(host: FakeRuntimeHost(gate: nil), coordinator: coordinator)
        #expect((resolved as? ConflictCoordinator) === coordinator)
    }

    @Test func noHostFallsBackToTheCoordinatorAndNilMeansNoLockSystem() {
        let coordinator = ConflictCoordinator()
        #expect((resolveBackendEditGate(host: nil, coordinator: coordinator) as? ConflictCoordinator)
            === coordinator)
        #expect(resolveBackendEditGate(host: nil, coordinator: nil) == nil)
        #expect(resolveBackendEditGate(host: FakeRuntimeHost(gate: nil), coordinator: nil) == nil)
    }

    @Test func theAppsHostGateIsTheCoordinatorTheFactoryAlsoHandsTheBackend() {
        let coordinator = ConflictCoordinator()
        let host = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: coordinator)
        let viaHost = resolveBackendEditGate(host: host, coordinator: coordinator)
        let direct = resolveBackendEditGate(host: nil, coordinator: coordinator)
        #expect((viaHost as? ConflictCoordinator) === coordinator)
        #expect((direct as? ConflictCoordinator) === coordinator)
    }

    // MARK: EditClearance.denialReason

    @Test func clearanceMapsToTheRefusalTextTheBackendsReturn() {
        #expect(EditClearance.clear.denialReason == nil)
        #expect(EditClearance.deny(reason: "no").denialReason == "no")
        // A gate that says "not yet" is refused with its note rather than let through unlocked.
        #expect(EditClearance.wait(note: "held by s2").denialReason == "held by s2")
    }

    @Test func theCoordinatorsClearanceTextIsWhatTheBackendsUsedToWriteThemselves() async {
        // Neither generic refusal tells the agent to stop, and a notice the arbiter attached wins.
        for resolution in [ConflictResolution.deferred, .cancelled] {
            let coordinator = ConflictCoordinator()
            let arbiter = StubArbiter(resolution: resolution)
            await coordinator.setArbiter(arbiter)
            let clearance = await resolveBackendEditGate(host: nil, coordinator: coordinator)!
                .clearEdit(session: session, task: "", files: ["Foo.swift"], toolCallID: "t1")
            withExtendedLifetime(arbiter) {}  // the coordinator holds its arbiter weakly
            let reason = clearance.denialReason
            #expect(reason?.contains("carry on with the rest of your task") == true)
            #expect(reason.flatMap(stopDirective(in:)) == nil)
        }
    }

    // MARK: Shared registry

    @Test func theHostLeasesFromTheRegistryTheFactoryShares() {
        let shared = ApprovalServerRegistry()
        let host = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: nil,
            approvalServers: shared)
        #expect(host.approvalServers === shared)
        // The default (tests) is a registry of its own, never a process-wide singleton.
        let a = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: nil)
        let b = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: nil)
        #expect(a.approvalServers !== b.approvalServers)
    }

    @Test func aStoreGivenAHostKeepsThatHostNotAParallelOne() throws {
        let shared = ApprovalServerRegistry()
        let host = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: nil,
            approvalServers: shared)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-threading-\(UUID().uuidString)")
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: now),
            transcriptsDir: dir.appendingPathComponent("transcripts"),
            now: now, runtimeHost: host
        ) { _ in ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) } }
        #expect(store.runtimeHost.approvalServers === shared)
        #expect(store.runtimeHost.approvalBrokers === host.approvalBrokers)
        #expect(store.runtimeHost.toolEndpointAdapter === host.toolEndpointAdapter)
    }

    // MARK: Construction

    @Test func everyBackendIsConstructedWithTheHostAndNoneNeedsOneToBeBuilt() async {
        let host = AppStore.makeRuntimeHost(
            containerManager: nil, claudeCredentialBroker: nil, conflictCoordinator: nil)
        let backends: [any AgentBackend] = [
            ClaudeCodeBackend(host: host),
            CodexAppServerBackend(host: host),
            CodexExecBackend(host: host),
            GrokBuildBackend(host: host),
            ACPBackend(configuration: .init(agent: .opencode), host: host),
        ]
        #expect(backends.count == 5)
        // The defaulted parameter keeps every existing call site and test compiling unchanged.
        let bare: [any AgentBackend] = [
            ClaudeCodeBackend(), CodexAppServerBackend(), CodexExecBackend(), GrokBuildBackend(),
            ACPBackend(configuration: .init(agent: .opencode)),
        ]
        #expect(bare.count == 5)
        for backend in backends + bare { await backend.shutdown() }
    }
}

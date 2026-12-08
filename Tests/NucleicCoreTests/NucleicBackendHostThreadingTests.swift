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

    // MARK: Shared registry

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

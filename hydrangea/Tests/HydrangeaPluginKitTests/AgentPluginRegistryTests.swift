import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

/// `AgentPluginRegistry` (platform plan A2 P9e): resolution shared by every host's registry. A linked
/// plugin builds its own ids; an id no linked plugin claims is `notInstalled`, with the sentence a
/// host shows for an unavailable session, and is never retargeted to another backend.
@Suite struct AgentPluginRegistryTests {
    private struct Backend<Tag: BackendTag>: AgentBackend {
        static var id: BackendID { Tag.id }

        var capabilities: BackendCapabilities {
            BackendCapabilities(
                interactiveApprovals: false, allowAlwaysScopes: [], canModifyToolInput: false,
                partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
                nativeResume: false, sandboxModes: [.readOnly], followUpWhileRunning: false)
        }

        func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
            AsyncThrowingStream { $0.finish() }
        }

        func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
            AsyncThrowingStream { $0.finish() }
        }

        func send(_ input: AgentInput) async throws {}
        func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String)
            async throws {}
        func interrupt() async {}
        func shutdown() async {}
    }

    private protocol BackendTag: Sendable { static var id: BackendID { get } }
    private enum Claude: BackendTag { static let id = BackendID.claudeCode }
    private enum Codex: BackendTag { static let id = BackendID.codex }
    private enum CodexExec: BackendTag { static let id = BackendID.codexExec }

    private final class RecordingLog: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(HydrangeaLogLevel, String)] = []
        var lines: [(HydrangeaLogLevel, String)] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append((level, message)) }
        }
    }

    private struct Registry: AgentPluginRegistry {
        let claims: [BackendID: LinkedAgentPlugin]
        let log: any HydrangeaLogSink

        init(linking plugins: [LinkedAgentPlugin], log: any HydrangeaLogSink) {
            claims = Self.claims(of: plugins)
            self.log = log
        }
    }

    private static let claude = LinkedAgentPlugin(
        AgentPluginManifest(name: "claude", backends: [.claudeCode])
    ) { _ in Backend<Claude>() }

    private static let codex = LinkedAgentPlugin(
        AgentPluginManifest(name: "codex", backends: [.codex, .codexExec])
    ) { id -> any AgentBackend in
        if id == .codexExec { return Backend<CodexExec>() }
        return Backend<Codex>()
    }

    @Test func eachLinkedPluginBuildsItsOwnIds() throws {
        let registry = Registry.linked([Self.claude, Self.codex], log: RecordingLog())
        #expect(registry.installed == [.claudeCode, .codex, .codexExec])
        #expect(registry.availability(.claudeCode) == .installed(plugin: "claude"))
        #expect(registry.availability(.codexExec) == .installed(plugin: "codex"))
        #expect(type(of: try registry.makeBackend(.claudeCode)).id == .claudeCode)
        #expect(type(of: try registry.makeBackend(.codex)).id == .codex)
        #expect(type(of: try registry.makeBackend(.codexExec)).id == .codexExec)
    }

    @Test func aMissingPluginIsNotInstalledAndNeverAnotherBackend() {
        let log = RecordingLog()
        let registry = Registry.linked([nil, Self.codex], log: log)
        #expect(registry.availability(.claudeCode) == .notInstalled(.claudeCode))
        #expect(throws: AgentPluginRegistryError.notInstalled(.claudeCode)) {
            _ = try registry.makeBackend(.claudeCode)
        }
        let error = AgentPluginRegistryError.notInstalled(.claudeCode)
        #expect(error.localizedDescription == "claudeCode is not installed on this host")
        #expect("\(error)" == "claudeCode is not installed on this host")

        // The session-factory shape: nil, with the miss logged once.
        #expect(registry.backend(.claudeCode) == nil)
        #expect(log.lines.count == 1)
        #expect(log.lines.first?.0 == .error)
        #expect(log.lines.first?.1 == "claudeCode is not installed on this host")
    }

    @Test func anInstalledPluginResolvesSilently() {
        let log = RecordingLog()
        let registry = Registry.linked([Self.claude], log: log)
        #expect(registry.backend(.claudeCode).map { type(of: $0).id } == .claudeCode)
        #expect(log.lines.isEmpty)
    }

    @Test func anEmptyRegistryInstallsNothing() {
        let registry = Registry.linked([], log: HydrangeaDiscardingLogSink())
        #expect(registry.installed.isEmpty)
        for id in [BackendID.claudeCode, .codex, .grok, .acp] {
            #expect(registry.availability(id) == .notInstalled(id))
        }
    }
}

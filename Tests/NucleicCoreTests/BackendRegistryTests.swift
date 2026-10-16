import Foundation
import Testing

@testable import NucleicCore

/// `NucleicBackendRegistry` (platform plan A2 P9a): Codex resolves through the Codex plugin's
/// manifest, an id no linked plugin claims answers `notInstalled` (never another backend), and the
/// factory switches' fallback keeps a miss non-fatal while logging it.
@Suite struct BackendRegistryTests {
    private final class RecordingLog: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(HydrangeaLogLevel, String)] = []
        var lines: [(HydrangeaLogLevel, String)] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append((level, message)) }
        }
    }

    private static let codex: NucleicBackendRegistry.Factory = { id in
        if id == .codexExec { return CodexExecBackend() }
        return CodexAppServerBackend()
    }

    @Test func codexResolvesToThePlugin() throws {
        #expect(CodexPlugin.manifest.backends == [.codex, .codexExec])
        let registry = NucleicBackendRegistry.linked(codex: Self.codex)
        #expect(registry.availability(.codex) == .installed(plugin: "codex"))
        #expect(registry.availability(.codexExec) == .installed(plugin: "codex"))
        #expect(type(of: try registry.makeBackend(.codex)).id == .codex)
        #expect(type(of: try registry.makeBackend(.codexExec)).id == .codexExec)
    }

    /// The other ids have no plugin yet (P9b–d), so the registry does not claim them.
    @Test func anIdNoPluginClaimsIsNotInstalled() {
        let registry = NucleicBackendRegistry.linked(codex: Self.codex)
        for id in [BackendID.claudeCode, .grok, .opencode, .acp] {
            #expect(registry.availability(id) == .notInstalled(id))
            #expect(throws: NucleicBackendRegistry.Error.notInstalled(id)) {
                _ = try registry.makeBackend(id)
            }
        }
    }

    @Test func aRemovedPluginAnswersNotInstalled() {
        let log = RecordingLog()
        let registry = NucleicBackendRegistry(log: log)
        #expect(registry.availability(.codex) == .notInstalled(.codex))
        #expect(throws: NucleicBackendRegistry.Error.notInstalled(.codexExec)) {
            _ = try registry.makeBackend(.codexExec)
        }
        #expect(
            NucleicBackendRegistry.Error.notInstalled(.codex).localizedDescription
                == "codex is not installed on this host")

        // The factory switches' path: the miss is logged, and the switch's own constructor runs.
        let backend = registry.makeBackend(.codex, fallback: Self.codex)
        #expect(type(of: backend).id == .codex)
        #expect(log.lines.count == 1)
        #expect(log.lines.first?.0 == .error)
        #expect(log.lines.first?.1.hasPrefix("codex is not installed on this host") == true)
    }

    private static let grok: NucleicBackendRegistry.Factory = { _ in GrokBuildBackend() }

    private static let acp: NucleicBackendRegistry.Factory = { id in
        ACPBackend(configuration: .init(agent: ACPAgent.forBackend(id) ?? .opencode))
    }

    /// A2 P9b/c: Grok resolves under the Grok plugin, and the five ACP ids under the one ACP plugin.
    @Test func grokAndACPResolveToTheirPlugins() throws {
        let registry = NucleicBackendRegistry.linked(
            codex: Self.codex, grok: Self.grok, acp: Self.acp)
        #expect(registry.availability(.grok) == .installed(plugin: "grok"))
        #expect(type(of: try registry.makeBackend(.grok)).id == .grok)
        #expect(ACPPlugin.manifest.backends == [.opencode, .openclaw, .hermes, .cursorAgent, .acp])
        for id in ACPPlugin.manifest.backends {
            #expect(registry.availability(id) == .installed(plugin: "acp"))
            #expect(try registry.makeBackend(id) is ACPBackend)
        }
        #expect(registry.availability(.claudeCode) == .notInstalled(.claudeCode))
    }

    @Test func aRemovedGrokOrACPPluginAnswersNotInstalled() {
        let log = RecordingLog()
        let registry = NucleicBackendRegistry.linked(codex: Self.codex, log: log)
        for id in [BackendID.grok, .opencode, .openclaw, .hermes, .cursorAgent, .acp] {
            #expect(registry.availability(id) == .notInstalled(id))
            #expect(throws: NucleicBackendRegistry.Error.notInstalled(id)) {
                _ = try registry.makeBackend(id)
            }
        }
        #expect(
            NucleicBackendRegistry.Error.notInstalled(.hermes).localizedDescription
                == "hermes is not installed on this host")

        // The factory switches' path: each miss is logged once and the switch's constructor runs.
        #expect(type(of: registry.makeBackend(.grok, fallback: Self.grok)).id == .grok)
        #expect(registry.makeBackend(.cursorAgent, fallback: Self.acp) is ACPBackend)
        #expect(log.lines.count == 2)
        #expect(log.lines.map(\.0) == [.error, .error])
        #expect(log.lines.first?.1.hasPrefix("grok is not installed on this host") == true)
    }

    @Test func anInstalledPluginIsNotLogged() {
        let log = RecordingLog()
        let registry = NucleicBackendRegistry.linked(codex: Self.codex, log: log)
        let backend = registry.makeBackend(.codexExec, fallback: { _ in CodexAppServerBackend() })
        #expect(type(of: backend).id == .codexExec)
        #expect(log.lines.isEmpty)
    }
}

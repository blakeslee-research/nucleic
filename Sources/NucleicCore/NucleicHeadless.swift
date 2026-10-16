import Foundation
// For `unsetenv` below: on Windows that name is NucleicProtocol's POSIX stand-in, not libc's.
// (Every other file here gets NucleicProtocol via a type it names; this one otherwise wouldn't.)
import HydrangeaProtocol

/// Shared bring-up for the headless hosts — `nucleicd` (the Hydrangea runner,
/// docs/HYDRANGEA_RUNNER.md §9) and `nucleic-hostd` (the Windows host,
/// docs/WINDOWS_PORT.md §11): the cockpit's object graph with no UI attached. Each host keeps
/// its own personality (runner: mesh `.cloud` kind, credential vault, pool heartbeats;
/// hostd: single-instance mutex, rendezvous file, broker supervision) and calls these three
/// steps for the parts that must never drift between them.
public enum NucleicHeadless {
    /// A daemon launched by launchd/a supervisor inherits the same blank-API-key hazard the
    /// GUI app scrubs: Claude/Grok/ACP CLIs prefer the env var over their logins, so a blank
    /// inherited key would 401 every session. Purge blanks; real keys stay.
    public static func scrubBlankAPIKeys(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        for key in [
            "ANTHROPIC_API_KEY", "XAI_API_KEY", "OPENCODE_API_KEY", "CURSOR_API_KEY",
            "HERMES_API_KEY",
        ] where SessionController.isBlankAPIKey(environment[key]) {
            unsetenv(key)
        }
    }

    /// The Windows host must inject its wslc broker engine — there is no defaultable sandbox
    /// mechanism on that platform (docs/WINDOWS_PORT.md §3.2).
    public struct MissingSandboxEngine: Error, CustomStringConvertible {
        public let description =
            "a headless host on this platform must inject a SandboxEngine (none is defaultable)"
    }

    /// A relocated storage root isn't reachable — the drive holding it isn't mounted, or the
    /// settings file that records where things went can't be read.
    ///
    /// The app blocks at launch with a dialog and lets the user reconnect the drive or pick a new
    /// location. A daemon has nobody to ask, so it refuses to start instead: coming up on the
    /// default locations would silently open a second, empty store and start writing a divergent
    /// history beside the user's real one.
    public struct StorageRootUnavailable: Error, CustomStringConvertible {
        public let details: [String]
        public var description: String {
            "refusing to start: " + details.joined(separator: "; ")
        }
    }

    /// The cockpit's object graph (NucleicApp.init), headless: same stores, same backend
    /// factory, no AppKit, no `AppleIntelligenceProvider` — intelligence stays on the Core
    /// default (heuristics) until the caller installs a provider (runner: delegated/mesh,
    /// hostd: Windows Foundry via the broker).
    ///
    /// `sandboxEngine` picks the container mechanism: macOS defaults to the in-process
    /// `ContainerEngine`; Windows callers MUST pass the wslc engine; Linux ignores it (the
    /// stub `ContainerManager` is the Linux story — the cloud container IS the sandbox).
    ///
    /// The new-chat *defaults* (`ModelCatalog.stored*`) live in the App layer and don't apply
    /// headlessly: a headless host receives model/effort explicitly in each dispatched
    /// `StartChatRequest`, so `AppStore`'s own field defaults are the right fallback and the
    /// phone's picker uses its built-in list (an empty `Welcome.modelCatalog` decodes to that
    /// fallback by design). Nothing to seed here.
    @MainActor
    public static func makeStore(
        support: URL, sandboxEngine: (any SandboxEngine)? = nil
    ) throws -> AppStore {
        // Resolve the user's storage locations before anything opens a store, and replay any move
        // an earlier run didn't finish. Unlike the app there's no dialog to fall back on, so an
        // unreachable root is fatal rather than negotiable — see ``StorageRootUnavailable``.
        let preflight = StorageLocationPreflight.run(
            store: StorageLocationStore(
                fileURL: support.appendingPathComponent(StorageLocationStore.fileName)),
            dataRoot: support)
        if preflight.isBlocking {
            throw StorageRootUnavailable(
                details: preflight.unavailable.map { "\($0.domain.displayName) is at "
                    + "\($0.expectedPath.path), which isn't available" }
                    + (preflight.readError.map { ["storage settings unreadable: \($0)"] } ?? []))
        }
        let locations = preflight.locations
        NucleicPaths.install(locations)

        let database = try GRDBMetadataStore(
            path: support.appendingPathComponent("nucleic.sqlite").path)
        let worktrees = GitWorktreeManager()
        let transcriptsDir = locations.sessions
        let approvalServerRegistry = ApprovalServerRegistry()
        // Both managers come from one workspace host (C1 D5), as in the app.
        let workspaceHost = NucleicWorkspaceHost(onSharedWorkspaceRemoved: { name in
            await approvalServerRegistry.teardown(containerName: name)
        })
        #if os(Windows)
        guard let sandboxEngine else { throw MissingSandboxEngine() }
        let containerManager = workspaceHost.containerManager(adapting: sandboxEngine)
        #elseif canImport(Containerization)
        let containerManager = sandboxEngine.map { workspaceHost.containerManager(adapting: $0) }
            ?? workspaceHost.containerManager(
                engine: workspaceHost.containerEngine(storageRoot: locations.containers))
        #else
        _ = sandboxEngine  // Linux: the stub manager has no engine seam (see doc above)
        let containerManager = workspaceHost.containerManager()
        #endif
        #if os(macOS)
        let macVMManager = workspaceHost.macVMManager(
            engine: workspaceHost.macVMEngine(storageRoot: locations.virtualMachines))
        #else
        let macVMManager = workspaceHost.macVMManager()  // Linux/Windows stub has no engine seam
        #endif
        let conflictCoordinator = ConflictCoordinator()
        // One broker owns the rotating Claude refresh-token lineage for the whole host. The same
        // instance prepares turns and supplies every backend's per-request token proxy; constructing
        // it inline below used to leave headless Claude backends with no provider, so concurrent CLI
        // processes refreshed the same rotating token independently and revoked one another.
        let claudeCredentialBroker = ClaudeCredentialBroker(containerManager: containerManager)
        #if os(Windows)
        // Windows has no host-side token-proxy listener yet; keep Claude's native credential
        // refresh rather than replacing it with a static bearer.
        let claudeOAuthTokenProvider: (@Sendable () async -> String?)? = nil
        #else
        let claudeOAuthTokenProvider: (@Sendable () async -> String?)? = {
            await claudeCredentialBroker.freshAccessToken()
        }
        #endif
        // The SDK runtime host over these same services, built once on the shared approval-server
        // registry and handed to the store and to every backend below (platform plan A2).
        let runtimeHost = AppStore.makeRuntimeHost(
            containerManager: containerManager,
            claudeCredentialBroker: claudeCredentialBroker,
            conflictCoordinator: conflictCoordinator,
            approvalServers: approvalServerRegistry)
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            storageLocations: locations,
            containerManager: containerManager,
            // Remote agent sign-in (docs/REMOTE_AGENT_LOGIN.md): a headless host brokers the
            // OAuth flows with NO local browser or loopback — the initiating device presents the
            // consent URL and captures the redirect, so no `openURL`/`promptForCode` is injected.
            // This is what lets a phone credential a fresh runner before any Mac holds a login;
            // the landed files then ride the existing per-turn seeding + mirror-back sweep.
            claudeCredentialBroker: claudeCredentialBroker,
            codexCredentialBroker: CodexCredentialBroker(),
            grokCredentialBroker: GrokCredentialBroker(),
            macVMManager: macVMManager,
            conflictCoordinator: conflictCoordinator,
            runtimeHost: runtimeHost
        ) { session in
            switch session.backend {
            case .codex, .codexExec:
                // Resolved through the backend registry under the Codex plugin (A2 P9a). The
                // backends still construct here; a miss falls back to the same constructors.
                let codex: NucleicBackendRegistry.Factory = { id in
                    if id == .codexExec {
                        return CodexExecBackend(
                            containerManager: containerManager,
                            macVMManager: macVMManager,
                            conflictCoordinator: conflictCoordinator,
                            approvalServerRegistry: approvalServerRegistry,
                            host: runtimeHost)
                    }
                    return CodexAppServerBackend(
                        containerManager: containerManager,
                        macVMManager: macVMManager,
                        conflictCoordinator: conflictCoordinator,
                        approvalServerRegistry: approvalServerRegistry,
                        host: runtimeHost)
                }
                return NucleicBackendRegistry.linked(codex: codex)
                    .makeBackend(session.backend, fallback: codex)
            case .claudeCode:
                return ClaudeCodeBackend(
                    configuration: .init(closeStdinAfterPrompt: true),
                    containerManager: containerManager,
                    macVMManager: macVMManager,
                    conflictCoordinator: conflictCoordinator,
                    approvalServerRegistry: approvalServerRegistry,
                    oauthTokenProvider: claudeOAuthTokenProvider,
                    host: runtimeHost)
            case .grok:
                // Resolved under the Grok plugin (A2 P9b); a miss falls back to the same constructor.
                let grok: NucleicBackendRegistry.Factory = { _ in
                    GrokBuildBackend(
                        conflictCoordinator: conflictCoordinator,
                        containerManager: containerManager,
                        approvalServerRegistry: approvalServerRegistry,
                        host: runtimeHost)
                }
                return NucleicBackendRegistry.linked(grok: grok)
                    .makeBackend(session.backend, fallback: grok)
            case .opencode, .openclaw, .hermes, .cursorAgent, .acp:
                // Resolved under the ACP plugin (A2 P9c), which serves all five ids; a miss falls
                // back to the same constructor.
                let acp: NucleicBackendRegistry.Factory = { id in
                    let agent = ACPAgent.forBackend(id) ?? .opencode
                    return ACPBackend(
                        configuration: .init(agent: agent),
                        conflictCoordinator: conflictCoordinator,
                        containerManager: containerManager,
                        macVMManager: macVMManager,
                        approvalServerRegistry: approvalServerRegistry,
                        host: runtimeHost)
                }
                return NucleicBackendRegistry.linked(acp: acp)
                    .makeBackend(session.backend, fallback: acp)
            }
        }
        // Headless runners accumulate the same per-session build output as the cockpit. Start the
        // process-lifetime minute sweep here because they have no NucleicApp initializer.
        InactiveWorktreeArtifactSweeper(database: database, worktrees: worktrees).start()
        return store
    }

    /// The same startup choreography as the cockpit's `.task`, minus UI concerns: arbitration,
    /// persisted projects/sessions/todos, scratch-dir GC, interrupted-transfer recovery. Run
    /// after `makeStore` and any host-personality configuration, before the sync server starts.
    @MainActor
    public static func loadPersistentState(_ store: AppStore) async {
        await store.activateConflictArbitration()
        await store.loadProjects()
        await store.loadSessions()
        store.sweepOrphanedScratchDirs()
        await store.recoverInterruptedTransfers()
        await store.loadTodos()
        // Headless hosts have no NucleicApp launch task to start lifecycle maintenance.
        // Keep the archived-worktree one-day grace period enforceable on runners and
        // Windows hosts too (the call is idempotent if startup is retried).
        store.startAutoArchivePolling()
    }
}

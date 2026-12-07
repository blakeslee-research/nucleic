// Nucleic's values for the container policy actor (C1 W4, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §2.2): the build channel, every container name, the Control panel labels, the construction shims
// over `NucleicWorkspaceHost` (D5), the health log's destination, and the product-only maintenance
// actions. The actor itself is the SDK's `ContainerWorkspaceManager`
// (hydrangea/Sources/HydrangeaWorkspaces/Container/ContainerWorkspaceManager.swift, moved by the C1 W5
// move), which reads none of these directly; `ContainerManager` is the app's name for it.
//
// Compiled on every platform; Linux uses the same portable manager and naming values.
import Foundation
import HydrangeaCore
#if canImport(os)
import os
#endif
#if canImport(Containerization)
import HydrangeaWorkspacesDarwin
#endif

/// The app's name for the SDK's container policy actor (C1 W5 move), so no call site changed.
public typealias ContainerManager = ContainerWorkspaceManager

let containerHealthLog = Logger(subsystem: "com.nucleic", category: "container.health")

extension WorkspaceLog {
    /// The manager's health lines into the app's `com.nucleic` / `container.health` log, each at the
    /// level the manager chose and wholly public, as the manager logged them before the move.
    static let nucleicContainerHealth = WorkspaceLog { level, message in
        switch level {
        case .debug: containerHealthLog.debug("\(message, privacy: .public)")
        case .info: containerHealthLog.info("\(message, privacy: .public)")
        case .notice: containerHealthLog.notice("\(message, privacy: .public)")
        case .error: containerHealthLog.error("\(message, privacy: .public)")
        case .fault: containerHealthLog.fault("\(message, privacy: .public)")
        }
    }
}

// `WorkspaceNaming.nucleic` is in ContainerSpecBuilders.swift, which every platform compiles (the
// legacy spec builder derives a spec's role from it). The host delegate, the spawn-timeout source
// and the construction proper are `NucleicWorkspaceHost`'s (NucleicWorkspaceHost.swift, C1 D5).

extension ContainerManager {
    #if os(Linux)
    /// Preserve the runner's construction shim while sharing the portable policy actor.
    public init(onSharedContainerRemoved: (@Sendable (String) async -> Void)? = nil) {
        self.init(
            engine: UnavailableContainerWorkspaceEngine(),
            host: NucleicWorkspaceHost(onSharedWorkspaceRemoved: onSharedContainerRemoved))
    }
    #endif

    #if canImport(Containerization)
    /// The app's manager built by a fresh ``NucleicWorkspaceHost`` (C1 D5), for call sites that
    /// build no host themselves (tests and the fakes they drive); the app, headless and hostd build
    /// through their host. `onSharedContainerRemoved` is invoked with a shared control container's
    /// **logical** name the moment that container is *permanently* removed, so the owner can
    /// release the container-scoped approval server and its control socket. An engine that is not
    /// yet an SDK engine is adapted (``NucleicWorkspaceHost/containerManager(adapting:)``).
    public init(
        engine: any SandboxEngine = ContainerEngine(),
        onSharedContainerRemoved: (@Sendable (String) async -> Void)? = nil
    ) {
        self.init(
            engine: Self.workspaceEngine(engine),
            host: NucleicWorkspaceHost(onSharedWorkspaceRemoved: onSharedContainerRemoved))
    }
    #else
    // Windows has no defaultable engine yet: hostd injects the wslc broker engine explicitly
    // once `Container/Windows/WslcContainerEngine.swift` lands (docs/WINDOWS_PORT.md §3.2).
    public init(
        engine: any SandboxEngine,
        onSharedContainerRemoved: (@Sendable (String) async -> Void)? = nil
    ) {
        self.init(
            engine: Self.workspaceEngine(engine),
            host: NucleicWorkspaceHost(onSharedWorkspaceRemoved: onSharedContainerRemoved))
    }
    #endif

    /// The manager over `engine`, with every port from `host` (C1 D5): its naming, live policy,
    /// delegate, provisioner, gate and spawn timeouts, and the app's health log.
    /// ``NucleicWorkspaceHost/containerManager(engine:)`` is the public spelling.
    init(engine: any ContainerWorkspaceEngine, host: NucleicWorkspaceHost) {
        self.init(
            engine: engine, naming: host.naming, policy: host.policyProvider,
            delegate: host.hostDelegate, provisioner: host.provisioner,
            gate: host.gateAttachment(for: engine), spawnTimeouts: host.spawnTimeouts,
            log: .nucleicContainerHealth)
    }

    /// The SDK engine the manager drives for an app `SandboxEngine`: the Apple-containerization engine
    /// conforms natively; any other (the wslc broker engine, test fakes) is adapted.
    static func workspaceEngine(_ engine: any SandboxEngine) -> any ContainerWorkspaceEngine {
        (engine as? any ContainerWorkspaceEngine) ?? SandboxEngineWorkspaceAdapter(base: engine)
    }

    // MARK: - App-shaped calls over the SDK-shaped manager

    /// Run `argv` inside the named container, returning a process handle (the app's env-convention
    /// form; no lifecycle effect). The session id and spawn-attempt key in `env` become the exec's
    /// attribution and phase observer (``NucleicExecConventions``), exactly as at the engine before.
    public func exec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int? = nil, gid: Int? = nil
    ) async throws -> any ProcessHandle {
        try await exec(
            name,
            NucleicExecConventions.workspaceExec(
                workdir: workdir, env: env, argv: argv, uid: uid, gid: gid, memoryLimitBytes: nil))
    }

    /// Post-mortem for an agent that exited 137/SIGKILL in container `name`, in the app's shape
    /// (``ContainerKillDiagnosis``, whose memory sample carries no CPU reading, as the engine always
    /// reported it). Pure lookup, no lifecycle effect. Best-effort.
    public func diagnoseContainerKill(name: String) async -> ContainerKillDiagnosis {
        let diagnosis = await diagnoseExit(name: name)
        return ContainerKillDiagnosis(
            containerRunning: diagnosis.running, probeUnanswered: diagnosis.probeUnanswered,
            oomKills: diagnosis.oomKills,
            sample: diagnosis.sample.map {
                ContainerResourceSample(
                    cpuPercent: 0, memoryUsedBytes: $0.memoryUsedBytes,
                    memoryTotalBytes: $0.memoryTotalBytes)
            })
    }

    /// The container's kernel-gate diagnostic (`gate: observe (2 subjects)`, `gate: unavailable
    /// (…)`), keyed by logical name; nil when the gate never attached (not running, non-Darwin).
    public func kernelGateStatus(name: String) async -> HydrangeaGateStatus? {
        guard let coordinator = gateCoordinator else { return nil }
        return await coordinator.status(container: physicalName(of: name))
    }

    /// The kernel-gate coordinator this manager's containers attach to (C1 D6): the one its
    /// Apple-containerization engine binds execs through, which the host that built the engine owns.
    /// `nil` for an engine without a guest gate (wslc, the test fakes). `AppStore` installs its gate
    /// delegate into this one.
    public nonisolated var gateCoordinator: HydrangeaGateCoordinator? {
        #if canImport(Containerization)
        (engine as? ContainerEngine)?.gateCoordinator
        #else
        nil
        #endif
    }

    /// The app's host delegate this manager reports to, when a ``NucleicWorkspaceHost`` built it
    /// (every app construction path does), so ``NucleicWorkspaceHost/init(managing:macVMManager:)``
    /// recovers the same one.
    public nonisolated var nucleicHostDelegate: NucleicWorkspaceHostDelegate? {
        hostDelegate as? NucleicWorkspaceHostDelegate
    }

    // MARK: - Names (app shims over `WorkspaceNaming.nucleic`)

    /// Per-channel suffix appended to every container name on non-release builds, so several
    /// installed Nucleic builds (release + beta + local dev, etc.) running against the **shared**
    /// on-disk container store don't collide on their per-container rootfs clones. Empty for the
    /// stable release; `-canary` / `-beta` / `-rc` / `-local` for the non-release channels. Baked in at
    /// build time from the `NUCLEIC_CHANNEL` define (mirrors NucleicApp's `BuildChannel`); NucleicCore
    /// is compiled with that define — see Package.swift.
    public nonisolated static let channelSuffix: String = {
        #if NUCLEIC_STABLE
        return ""
        #elseif NUCLEIC_RC
        return "-rc"
        #elseif NUCLEIC_BETA
        return "-beta"
        #elseif NUCLEIC_CANARY
        return "-canary"
        #else
        return "-local"
        #endif
    }()

    /// Every non-empty `channelSuffix` a build can carry. Used to tell a stable build's untagged
    /// containers apart from other channels' tagged ones during disk GC. Keep in lockstep with the
    /// `channelSuffix` cases above.
    public nonisolated static let nonReleaseSuffixes = ["-local", "-canary", "-beta", "-rc"]

    /// Whether a container/clone name belongs to THIS build channel's namespace. The on-disk
    /// container store is shared across installed builds, so the launch-time disk GC uses this to
    /// reap only its own channel's clones and never another build's. A non-release build owns names
    /// ending in its `channelSuffix`; the stable release owns names carrying none of the non-release
    /// tags.
    public nonisolated static func ownsContainer(named name: String) -> Bool {
        WorkspaceNaming.nucleic.owns(name)
    }

    /// Stable container name for a session: `nucleic-<short><channelSuffix>`. Lowercased because
    /// `UUID().uuidString` (hence `SessionID.short`) is uppercase, while container names are
    /// conventionally lowercase and our reconcile parser matches lowercase hex.
    public nonisolated static func containerName(for session: SessionID) -> String {
        WorkspaceNaming.nucleic.sessionContainer(for: session)
    }

    /// The logical-name prefix every throwaway box a session creates with `linux_container` carries
    /// (`ClaudeCodeBackend.agentContainerName`). Session-scoped by construction, so a name test is
    /// enough to tell which chat owns a scratch box — used by the Systems inventory's attribution and
    /// by ``holdForBackgroundWait(_:)``, which has to cover a chat's scratch boxes as well as its own
    /// sandbox. The per-channel suffix rides on the *end* of the composed name, so it isn't here.
    public nonisolated static func agentContainerPrefix(for session: SessionID) -> String {
        WorkspaceNaming.nucleic.scratchPrefix(for: session)
    }

    /// The session-agnostic head of that name (`nucleic-scr-`) — "is this logical name a scratch box
    /// at all?", for the sweeps that reason about every chat's boxes at once.
    public nonisolated static let agentContainerNamePrefix = WorkspaceNaming.nucleic.scratchNamePrefix

    /// The single **primary** container shared by all Nucleic Control projects that haven't
    /// opted into per-session containers (`nucleic-control<channelSuffix>`). Deliberately not of the
    /// `nucleic-<8 hex>` shape, so the reconcile/list parser never mistakes it for a per-session
    /// container (and so a per-session `teardown` never removes it). Its busy/idle lifecycle is
    /// ref-counted by name across every control session that uses it. Used by every backend when
    /// backend-splitting is off; with splitting on, each agent family gets its own suffixed sibling.
    public static let sharedControlContainerName = WorkspaceNaming.nucleic.sharedControl

    /// The per-family shared control containers, used only when
    /// `ContainerServiceSettings.splitControlContainersByBackend` is on — one sandbox per agent
    /// family so competitive Claude / GPT / xAI agents can't kill each other's processes
    /// ("agenticide") in a shared box. Each carries the `channelSuffix` at the very end (e.g.
    /// `nucleic-control-codex-beta`).
    public static let claudeControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .claude)
    public static let codexControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .codex)
    public static let xaiControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .xai)
    public static let opencodeControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .opencode)
    public static let openclawControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .openclaw)
    public static let hermesControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .hermes)
    public static let cursorControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .cursor)
    public static let googleControlContainerName = WorkspaceNaming.nucleic.sharedControl(family: .google)

    /// Every shared control container name that can exist, primary first. Lifecycle sweeps
    /// (reconcile, teardown, status, recreate) iterate this so they stay correct no matter how the
    /// split setting is currently configured.
    public static let allSharedControlContainerNames = WorkspaceNaming.nucleic.allSharedControls

    /// The shared control container a session should use, given its backend and whether
    /// backend-splitting is on. With splitting off, every backend shares `nucleic-control`; with it
    /// on, each agent family gets its own sandbox: Claude → `nucleic-control-claude`, GPT/Codex →
    /// `nucleic-control-codex`, xAI/Grok → `nucleic-control-xai`, and so on.
    public nonisolated static func sharedContainerName(
        for backend: BackendID, split: Bool
    ) -> String {
        WorkspaceNaming.nucleic.sharedControl(for: backend, split: split)
    }

    /// The logical control-container names that run under a **randomized** physical name: the
    /// per-agent-family containers. The primary is excluded — when splitting is off it's the lone
    /// control sandbox, so there's no sibling for an agent to target.
    public nonisolated static let randomizedControlNames: Set<String> =
        WorkspaceNaming.nucleic.randomizedControls

    /// Compose the physical name for a randomized control container from a fun `word`:
    /// `nucleic-control-<word><channelSuffix>`. Crucially the agent *family is not encoded*, so an
    /// agent that glimpses a sibling's name can't tell which family it serves; only the trusted host
    /// UI maps name → type. The channel tag stays last so the disk-GC's `ownsContainer` scoping still
    /// works. Pure, for testability.
    public nonisolated static func physicalControlName(word: String) -> String {
        WorkspaceNaming.nucleic.physicalControl(word: word)
    }

    /// Friendly type label for a shared control container's *logical* name (Control panel heading).
    public nonisolated static func controlTypeLabel(forLogical logical: String) -> String {
        switch logical {
        case claudeControlContainerName: return "Claude"
        case codexControlContainerName: return "Codex"
        case xaiControlContainerName: return "Grok"
        case opencodeControlContainerName: return "OpenCode"
        case openclawControlContainerName: return "OpenClaw"
        case hermesControlContainerName: return "Hermes"
        case cursorControlContainerName: return "Cursor"
        case googleControlContainerName: return "Antigravity"
        default: return "Shared"
        }
    }

    // MARK: - Product maintenance actions

    /// The shared control containers that currently exist this run, each with its friendly type
    /// label and its **actual (randomized) name**, for the Control panel — which shows the type as
    /// the heading and the opaque name as subtext. Only materialized containers appear.
    public func controlContainers() async -> [ControlContainerEntry] {
        await sharedControlInventory().map {
            ControlContainerEntry(
                typeLabel: Self.controlTypeLabel(forLogical: $0.logicalName), name: $0.physicalName,
                logicalName: $0.logicalName, running: $0.running)
        }
    }

    /// Drop cached sandbox images that neither the default nor any project in `projectImages` uses
    /// and that no container has started from recently (``ContainerEngine/pruneUnusedImages``).
    /// The default image is always kept, whatever the caller passes.
    @discardableResult
    public func pruneUnusedImages(projectImages: Set<String>) async -> Int {
        #if canImport(Containerization)
        guard let engine = engine as? ContainerEngine else { return 0 }
        return await engine.pruneUnusedImages(
            keeping: projectImages.union([ProjectSandbox.defaultImage]))
        #else
        return 0
        #endif
    }

    /// Refresh the npm-based agent CLIs (Codex + Claude Code) **in place** inside every running
    /// shared control container — the "Check for updates" action. Runs `npm install -g …@latest`
    /// as root so a new Codex/Claude Code release (and the models it unlocks) is available
    /// immediately, without a full image re-pull or an app update. Only touches containers that are
    /// currently live — an in-place upgrade only makes sense against a running guest; a stopped one
    /// gets the fresh CLI the next time its rootfs is (re-)created from a rebuilt image. Grok is
    /// installed via its own curl installer into a root-only tree and isn't refreshed here; it rides
    /// image re-creation. Best-effort per container; returns a per-container summary. The busy
    /// ref-count is held for the duration (``beginMaintenance(_:)``) so the idle timer can't stop a
    /// container mid-update.
    public func updateAgentCLIs() async -> [AgentCLIUpdateResult] {
        // Root env with a full PATH (npm lives at /usr/local/bin) and the update-notifier silenced.
        let env = [
            "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME": "/root",
            "NO_UPDATE_NOTIFIER": "1",
        ]
        var results: [AgentCLIUpdateResult] = []
        for name in naming.allSharedControls {
            guard let phys = await beginMaintenance(name) else { continue }
            let label = Self.controlTypeLabel(forLogical: name)
            let install = await engine.runCapturing(
                name: phys,
                argv: ["npm", "install", "-g", "@openai/codex@latest", "@anthropic-ai/claude-code@latest"],
                env: env, user: WorkspaceUser(uid: 0, gid: 0))
            if let install, install.exitCode == 0 {
                // Report the resulting versions (best-effort — a missing `--version` doesn't fail it).
                let ver = await engine.runCapturing(
                    name: phys,
                    argv: ["sh", "-c", "codex --version 2>/dev/null; claude --version 2>/dev/null"],
                    env: env, user: WorkspaceUser(uid: 0, gid: 0))
                let detail = ver?.output.trimmingCharacters(in: .whitespacesAndNewlines)
                results.append(AgentCLIUpdateResult(
                    container: label, success: true,
                    detail: (detail?.isEmpty == false) ? detail! : "Updated"))
            } else {
                results.append(AgentCLIUpdateResult(
                    container: label, success: false,
                    detail: install?.output.trimmingCharacters(in: .whitespacesAndNewlines)
                        ?? "Container not running"))
            }
            endMaintenance(name)
        }
        return results
    }
}

// MARK: - The app's ports into the manager

#if canImport(Containerization)
/// Each started container's current VM generation goes to the kernel gate
/// (docs/HYDRANGEAOS_KERNEL_GATE.md G3), which pushes its lock-projected policy and subscribes to its
/// events, through the SDK's `HydrangeaGateEngineAttachment` over the engine's own transport (C1 D6;
/// `NucleicWorkspaceHost.gateAttachment(for:)` builds it, Darwin engine only). Idempotent per
/// generation, so the every-turn call costs one actor hop; a replaced VM (restart, emergency
/// replacement) is a new generation and re-attaches. The old app name remains for its readers.
typealias NucleicKernelGateAttachment = HydrangeaGateEngineAttachment
#endif

// `NucleicSpawnTimeoutSource` (the spawn watchdog's timeouts as quorum evidence) moved to
// NucleicWorkspaceHost.swift with the host that supplies it (D5).

/// An app `SandboxEngine` that is not itself a `ContainerWorkspaceEngine` (the Windows wslc broker
/// engine, the test fakes), seen through the SDK protocol the manager drives. Every call forwards;
/// it remains only until those engines conform themselves (N1 for wslc, the fake migration for the
/// tests); the Apple-containerization engine never goes through it (C1 D5).
/// the exec's typed attribution goes back into the env conventions the engine reads
/// (``NucleicExecConventions/sandboxArguments(for:)``).
struct SandboxEngineWorkspaceAdapter: ContainerWorkspaceEngine {
    let base: any SandboxEngine

    var kind: WorkspaceEngineKind { "sandboxEngine" }
    var localStorageRoot: URL? { base.localStorageRoot }

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }

    func reconcileDisk(keep: WorkspaceKeepSet) async {
        await base.reconcileDisk(keepNames: keep.names, keepPrefixes: keep.prefixes)
    }

    func reclaimMemoryNow() async { await base.reclaimMemoryNow() }

    func stopAllForRelocation() async {
        for name in await base.list().sorted() { await base.stop(name: name) }
    }

    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        let started = try await base.ensureRunning(spec)
        return WorkspaceStarted(name: started.name, hostGateway: started.hostGateway, generation: 0)
    }

    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        let legacy = NucleicExecConventions.sandboxArguments(for: exec)
        return try await base.exec(
            name: name, workdir: exec.workdir, env: legacy.env, argv: exec.argv, uid: legacy.uid,
            gid: legacy.gid, memoryLimitBytes: exec.memoryLimitBytes)
    }

    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    {
        await base.runCapturing(name: name, argv: argv, env: env, uid: user.uid, gid: user.gid)
    }

    func stop(name: String) async { await base.stop(name: name) }
    func restart(name: String) async -> Bool { await base.restart(name: name) }
    func remove(name: String) async -> Bool { await base.remove(name: name) }
    func isRunning(_ name: String) async -> Bool { await base.isRunning(name) }
    func containerExists(_ name: String) async -> Bool { await base.containerExists(name) }
    func list() async -> [String] { await base.list() }

    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        await base.sampleResourceUsage(name: name)
    }

    func currentDownloadProgress() async -> WorkspaceDownloadProgress? {
        await base.currentDownloadProgress()
    }

    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe {
        await base.probeControlPlane(name: name)
    }

    func probeDNS(name: String, hostname: String) async -> WorkspaceDNSProbe {
        await base.probeDNS(name: name, hostname: hostname)
    }

    func resetNetwork() async { await base.resetNetwork() }

    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        let diagnosis = await base.diagnoseKill(name: name)
        return WorkspaceExitDiagnosis(
            running: diagnosis.containerRunning, probeUnanswered: diagnosis.probeUnanswered,
            oomKills: diagnosis.oomKills, sample: diagnosis.sample?.resourceSample)
    }

    func removeDefaultRootfs() async { await base.removeDefaultRootfs() }
    func prefetchDefaultImage() async { await base.prefetchDefaultImage() }

    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus {
        await base.checkDefaultImageUpdate()
    }

    func sessionHostGateway() async throws -> String? { try await base.sessionHostGateway() }
}

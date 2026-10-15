// Nucleic's values for the container policy actor (C1 W4, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §2.2): the build channel, every container name, the Control panel labels, the settings-backed
// construction, and the product-only maintenance actions. ContainerManager.swift reads none of these
// directly — it takes a `WorkspaceNaming`, a policy, a delegate and a provisioner — so moving it into
// the SDK (W5) is a rename, and this file stays in the app.
//
// Compiled wherever ContainerManager.swift is (macOS and Windows); Linux builds the LinuxSupport.swift
// stub instead, which keeps its own statics.
#if !os(Linux)
import Foundation
import HydrangeaCore
#if canImport(os)
import os
#endif

let containerHealthLog = Logger(subsystem: "com.nucleic", category: "container.health")

extension WorkspaceNaming {
    /// Nucleic's container and VM names: `nucleic-<short>`, `nucleic-scr-…`, `nucleic-control*`,
    /// `nucleic-mac-`/`nucleic-lin-`, each carrying this build's channel suffix. Equal byte for byte
    /// to every name earlier builds produced, so the launch GC still recognizes and keeps existing
    /// containers (pinned by ContainerNamingGoldenTests).
    public static let nucleic = WorkspaceNaming(
        prefix: "nucleic", channelSuffix: ContainerManager.channelSuffix,
        nonReleaseSuffixes: ContainerManager.nonReleaseSuffixes)
}

/// The app's host delegate for the container manager: a permanently removed shared control
/// container releases its container-scoped approval server and control socket.
struct SharedContainerRemovalDelegate: WorkspaceHostDelegate {
    let onRemoved: @Sendable (String) async -> Void

    func sharedWorkspaceRemoved(_ logicalName: String) async { await onRemoved(logicalName) }
}

extension ContainerManager {
    #if canImport(Containerization)
    /// The app's manager: Nucleic's naming, the settings-backed policy (read live), and the app's
    /// provisioner. `onSharedContainerRemoved` is invoked with a shared control container's
    /// **logical** name the moment that container is *permanently* removed, so the owner can
    /// release the container-scoped approval server and its control socket.
    public init(
        engine: any SandboxEngine = ContainerEngine(),
        onSharedContainerRemoved: (@Sendable (String) async -> Void)? = nil
    ) {
        self.init(
            engine: engine, naming: .nucleic, policy: { ContainerServiceSettings.workspacePolicy() },
            delegate: onSharedContainerRemoved.map { SharedContainerRemovalDelegate(onRemoved: $0) },
            provisioner: NucleicWorkspaceProvisioner())
    }
    #else
    // Windows has no defaultable engine yet: hostd injects the wslc broker engine explicitly
    // once `Container/Windows/WslcContainerEngine.swift` lands (docs/WINDOWS_PORT.md §3.2).
    public init(
        engine: any SandboxEngine,
        onSharedContainerRemoved: (@Sendable (String) async -> Void)? = nil
    ) {
        self.init(
            engine: engine, naming: .nucleic, policy: { ContainerServiceSettings.workspacePolicy() },
            delegate: onSharedContainerRemoved.map { SharedContainerRemovalDelegate(onRemoved: $0) },
            provisioner: NucleicWorkspaceProvisioner())
    }
    #endif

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
        guard let engine = engine as? ContainerEngine else { return 0 }
        return await engine.pruneUnusedImages(
            keeping: projectImages.union([ProjectSandbox.defaultImage]))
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
                env: env, uid: 0, gid: 0)
            if let install, install.exitCode == 0 {
                // Report the resulting versions (best-effort — a missing `--version` doesn't fail it).
                let ver = await engine.runCapturing(
                    name: phys,
                    argv: ["sh", "-c", "codex --version 2>/dev/null; claude --version 2>/dev/null"],
                    env: env, uid: 0, gid: 0)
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
#endif

import Foundation

// Value types for the sidebar "Control" panel — the cross-session view of the whole Nucleic
// Control subsystem (the shared sandbox container, autoship/merge-queue, file locks, and the
// git-interceptor activity feed). All four are Control-only by design, so the panel is the one
// place that gathers them. `AppStore.controlSnapshot()` builds a `ControlSnapshot`; the view
// polls it.

/// Which in-container interceptor shim emitted an activity event.
public enum InterceptorTool: String, Sendable, Equatable {
    case git
    case gh
}

/// One operation an in-container interceptor shim observed for a Nucleic Control session, recorded
/// for the Control panel's activity feed. Every mutating op a shim reports — `git` (POST
/// `/git-event`, merges/commits/rebases) or `gh` (POST `/gh-event`, PR/release/API actions) —
/// becomes one of these, newest-first and capped, so the feed shows what the agents' own tools did
/// (detected with certainty), not a guess.
public struct GitInterceptorEvent: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let sessionID: SessionID
    public let sessionTitle: String
    /// Which shim observed this op.
    public let tool: InterceptorTool
    /// Normalized op kind: from `GitCommandSummary.classify` (`merge`, `commit`, …) for `git`, or
    /// `GhCommandSummary.classify` (`pr.create`, `pr.merge`, `release.create`, …) for `gh`.
    public let kind: String
    /// Human one-liner (e.g. "Merge feature/x", "Open PR: Fix the bug").
    public let label: String
    /// SF Symbol for the op's glyph (shared with the step-list rendering).
    public let symbol: String
    /// A merge landing — `git merge` or `gh pr merge`; the op autoship + lock-release care about.
    public let isMerge: Bool
    /// The real tool's exit code (0 = succeeded). A non-zero op is shown as failed.
    public let exitCode: Int
    public let at: Date

    public var succeeded: Bool { exitCode == 0 }

    public init(
        id: UUID = UUID(), sessionID: SessionID, sessionTitle: String, tool: InterceptorTool = .git,
        kind: String, label: String, symbol: String, isMerge: Bool, exitCode: Int, at: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.sessionTitle = sessionTitle
        self.tool = tool
        self.kind = kind
        self.label = label
        self.symbol = symbol
        self.isMerge = isMerge
        self.exitCode = exitCode
        self.at = at
    }
}

/// One ordinary (non-git) command the in-container interceptor observed for a Nucleic Control
/// session — `grep`, `cat`, `find`, `npm`, … — recorded for the Control panel's command feed and
/// the structured log. Reported by the command-interceptor shim (rich: argv + capped output) or
/// the bash command tracer (metadata only), classified by ``CommandSummary``. Newest-first and
/// capped, so the feed shows the ground truth of what the agent's shell actually ran.
public struct CommandInterceptorEvent: Identifiable, Sendable, Equatable {
    /// How the op was observed: the output-capturing shim, or the lightweight bash tracer.
    public enum Source: String, Sendable, Equatable {
        case shim     // the per-command Node shim — carries capped stdout/stderr
        case tracer   // the bash BASH_ENV tracer — metadata only (line/cwd/exit/duration)
        case hydrashell     // the hydrashell agent shell's exec gate — structured argv, metadata only
    }

    public let id: UUID
    public let sessionID: SessionID
    public let sessionTitle: String
    /// The resolved command name (`grep`, `cat`, `npm`, …).
    public let command: String
    /// Coarse bucket from ``CommandSummary`` (`read`, `search`, `list`, `text`, `fs`, `delete`,
    /// `build`, `run`, `network`, `archive`, `info`, `other`) — for grouping/coloring.
    public let category: String
    /// Human one-liner (e.g. `Search for "TODO"`, `Read main.swift`).
    public let label: String
    /// SF Symbol for the op's glyph (shared with the feed row rendering).
    public let symbol: String
    /// True for filesystem writes/deletes the UI may want to emphasize.
    public let isMutating: Bool
    /// The real command's exit code (0 = succeeded). A non-zero op is shown as failed.
    public let exitCode: Int
    /// Wall-clock duration of the command, when the reporter measured it (nil = unknown).
    public let durationMs: Int?
    /// A capped, single-line preview of the command's output (first non-empty line of stdout, or
    /// stderr when stdout was empty), for the feed's secondary line. Empty when none was captured
    /// (the tracer captures no output).
    public let outputPreview: String
    public let source: Source
    public let at: Date

    public var succeeded: Bool { exitCode == 0 }

    public init(
        id: UUID = UUID(), sessionID: SessionID, sessionTitle: String, command: String,
        category: String, label: String, symbol: String, isMutating: Bool, exitCode: Int,
        durationMs: Int?, outputPreview: String, source: Source, at: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.sessionTitle = sessionTitle
        self.command = command
        self.category = category
        self.label = label
        self.symbol = symbol
        self.isMutating = isMutating
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.outputPreview = outputPreview
        self.source = source
        self.at = at
    }
}

/// The autoship state of one Nucleic Control session, for the Control panel. A session appears
/// when it has autoship armed (`Session.autoShip`) or the merge queue has acted on it (a non-nil
/// `status`), so the section reads as "armed → in-flight → landed/failed".
public struct AutoshipEntry: Identifiable, Sendable, Equatable {
    public let id: SessionID
    public let title: String
    /// Where this session ships: the branch it merges into (e.g. `dev`), or the upstream it
    /// publishes to (e.g. `origin/nucleic/fix-login`) when `isPush`.
    public let target: String
    /// Latest merge-queue status, or nil for "armed, nothing in flight yet".
    public let status: ShipStatus?
    /// Whether this session's ship destination publishes its own branch rather than merging
    /// (`ShipDestination.push`) — the row's verb and glyph follow it.
    public let isPush: Bool
    /// While `.merging`: what the merge is parked behind (`AppStore.shipWaitReasons`), or nil
    /// when it is actually running.
    public let waitingFor: String?

    public init(
        id: SessionID, title: String, target: String, status: ShipStatus?, isPush: Bool = false,
        waitingFor: String? = nil
    ) {
        self.id = id
        self.title = title
        self.target = target
        self.status = status
        self.isPush = isPush
        self.waitingFor = waitingFor
    }
}

/// Health of the shared Nucleic Control container, for the Control panel's container section and
/// the header rollup. Resources come from settings; `running`/`exists` are a best-effort probe of
/// the `container` runtime; the session/project counts come from `AppStore`'s own state.
/// One shared control container as shown in the Control panel: its friendly **type** (the heading —
/// "Shared" / "Claude" / "Codex" / "Grok") and its **actual** container name (opaque, randomized per
/// creation so an agent can't recognize or target a sibling sandbox), shown as subtext.
public struct ControlContainerEntry: Sendable, Equatable, Identifiable {
    public let typeLabel: String
    public let name: String
    /// The stable **logical** name (`nucleic-control`, `nucleic-control-claude`, …) behind the
    /// randomized physical `name`. Never shown — it's the key everything per-container is looked up
    /// by: which sessions land here (`ContainerManager.sharedContainerName(for:split:)`) and this
    /// box's own resource sample. Without it the panel can only report container-wide aggregates,
    /// which is what made every split container repeat one figure.
    public let logicalName: String
    public let running: Bool
    /// Live (non-archived) Control chats assigned to **this** container — not the app-wide total.
    public var sessions: Int
    /// Of those, the ones with an agent process actually live in this box right now (mid-turn,
    /// provisioning, or parked on an approval). This is the "N active" the row reports.
    public var activeSessions: Int
    /// Legacy live-only compatibility snapshot of CPU/memory for **this** container. It is set
    /// only for a genuinely live telemetry reading; UI must use
    /// `AppStore.controlContainerUsageReadings[logicalName]` to distinguish stale and unavailable.
    public var usage: ContainerResourceSample?
    public var id: String { name }

    public init(
        typeLabel: String, name: String, logicalName: String, running: Bool,
        sessions: Int = 0, activeSessions: Int = 0, usage: ContainerResourceSample? = nil
    ) {
        self.typeLabel = typeLabel
        self.name = name
        self.logicalName = logicalName
        self.running = running
        self.sessions = sessions
        self.activeSessions = activeSessions
        self.usage = usage
    }
}

/// One container the manager has materialized during this app run. The manager deliberately keeps
/// the logical name as its public identity while exposing the physical runtime name for trusted UI.
/// AppStore uses this narrow read model to attach per-session containers (including Orchestra
/// workers) to their owning chats in the Systems sidebar.
struct MaterializedContainerEntry: Sendable, Equatable {
    let logicalName: String
    let physicalName: String
    let running: Bool
}

/// Outcome of an in-place agent-CLI update (Settings ▸ Control ▸ "Check for updates") for a single
/// running shared control container. Reports the container's friendly type label, whether the
/// `npm install -g …@latest` succeeded, and a short detail tail — the resulting CLI versions on
/// success, or the error/output tail on failure — for the confirmation surfaced to the user.
public struct AgentCLIUpdateResult: Sendable, Equatable, Identifiable {
    public let container: String
    public let success: Bool
    public let detail: String
    public var id: String { container }

    public init(container: String, success: Bool, detail: String) {
        self.container = container
        self.success = success
        self.detail = detail
    }
}

/// Result of an asset auto-update check for the sandbox **base image** — whether the registry serves
/// a newer image than the one the app has unpacked, compared cheaply by manifest digest (a HEAD
/// request, no layer download). Lets a refreshed image (e.g. a rebuilt toolchain re-pushed to the
/// pinned tag) reach installed apps **without** an app release; the app surfaces `.updateAvailable`
/// and applies it by re-pulling (Force re-creation). `.checking`/`.idle` are UI-transient states the
/// engine never returns.
public enum ImageUpdateStatus: Sendable, Equatable {
    /// Not yet checked this run.
    case idle
    /// A check is in flight.
    case checking
    /// The unpacked image matches the registry's current digest.
    case upToDate
    /// The registry serves a newer digest than the unpacked image — an update is available.
    case updateAvailable
    /// No image is cached yet (never pulled on this machine); the first session pulls the latest.
    case notInstalled
    /// The check couldn't complete (offline, registry error, auth) — treated as "unknown", never as
    /// up to date. Carries a short reason for the settings surface.
    case unknown(String)
}

/// Progress of acquiring the sandbox container's on-disk artifacts — the one-time downloads that
/// gate a Control session's first turn and are the usual cause of a slow first response: the Linux
/// kernel, the vminitd init filesystem, and (the dominant cost) the `nucleic-sandbox` base image,
/// then the image's unpack to the cached ext4 rootfs. `ContainerEngine` publishes this while a
/// pull/download is in flight so the Control panel can show a progress bar and the chat can explain
/// the delay; it's `nil` once every artifact is cached (the steady state on every later launch).
public struct ContainerDownloadProgress: Sendable, Equatable {
    /// Which artifact the engine is acquiring right now.
    public enum Phase: String, Sendable, Equatable {
        case kernel   // the Linux kernel blob
        case initfs   // the vminitd init filesystem image
        case image    // the sandbox base image — the large, dominant download
        case unpack   // unpacking the pulled image into the cached ext4 rootfs
    }

    public let phase: Phase
    /// Bytes pulled so far for the current phase (best-effort; 0 when the source reports no size,
    /// e.g. an indeterminate kernel blob or the unpack step).
    public let receivedBytes: Int64
    /// Total bytes expected for the current phase, or 0 when unknown (→ an indeterminate bar).
    public let totalBytes: Int64

    public init(phase: Phase, receivedBytes: Int64 = 0, totalBytes: Int64 = 0) {
        self.phase = phase
        self.receivedBytes = max(0, receivedBytes)
        self.totalBytes = max(0, totalBytes)
    }

    /// A 0…1 completion fraction when the total is known, else `nil` — the caller then shows an
    /// indeterminate (sweeping) bar rather than a misleading 0%.
    public var fraction: Double? {
        totalBytes > 0 ? min(1, max(0, Double(receivedBytes) / Double(totalBytes))) : nil
    }

    /// Short human label for the active phase, for the panel bar and the chat delay line.
    public var label: String {
        switch phase {
        case .kernel: return "Downloading runtime kernel"
        case .initfs: return "Downloading container runtime"
        case .image:  return "Downloading sandbox image"
        case .unpack: return "Unpacking sandbox image"
        }
    }

    /// A compact "12 / 480 MB" byte readout when a total is known, else `nil`.
    public var byteDetail: String? {
        guard totalBytes > 0 else { return nil }
        func mb(_ b: Int64) -> String { String(format: "%.0f", Double(b) / 1_048_576) }
        return "\(mb(receivedBytes)) / \(mb(totalBytes)) MB"
    }
}

public struct ControlContainerInfo: Sendable, Equatable {
    /// The app-wide container-service master switch. When off, Control features are inert.
    public let serviceEnabled: Bool
    /// A shared control container exists (running or stopped).
    public let exists: Bool
    /// It is currently running.
    public let running: Bool
    /// The materialized control container(s) this run, each with its type label + actual name. Empty
    /// when none has been created yet (the panel then shows the aggregate "Not created" state).
    public let entries: [ControlContainerEntry]
    public let cpus: Int
    public let memoryGiB: Int
    /// Live (non-archived) sessions across Nucleic Control projects.
    public let activeSessions: Int
    /// Number of Nucleic Control projects.
    public let controlProjects: Int

    public init(
        serviceEnabled: Bool, exists: Bool, running: Bool, entries: [ControlContainerEntry], cpus: Int,
        memoryGiB: Int, activeSessions: Int, controlProjects: Int
    ) {
        self.serviceEnabled = serviceEnabled
        self.exists = exists
        self.running = running
        self.entries = entries
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.activeSessions = activeSessions
        self.controlProjects = controlProjects
    }
}

/// One running per-session guest VM as shown in the Control panel's Virtual Machines section: the
/// friendly session **title** as the heading, which guest OS it runs (macOS vs. Linux, shown as the
/// row's subtext), its live status (booting vs. running), a best-effort CPU/RAM sample, and — when we
/// can map it back to a live session — the id the "Observe" button needs to open that chat's live VM
/// monitor. VMs are a Control-adjacent resource (one per session, host-side), so the cross-session
/// Control panel surfaces their status and load alongside the shared container.
/// The coarse lifecycle of a guest VM as the Control panel's resource monitor renders it. `booting`
/// and `running` are the two live states the status dot already distinguished; `suspended` (frozen in
/// RAM, CPU stopped) and `resuming` (thawing back) are the paused-lifecycle states the monitor now
/// surfaces so a frozen guest doesn't masquerade as a live one behind stale CPU/RAM meters.
public enum ControlVMStatus: Sendable, Equatable {
    /// Up but not yet reachable (no NAT IP) — the amber "still coming up" dot.
    case booting
    /// Live and reachable — green dot, live CPU/RAM meters.
    case running
    /// Suspended via a `suspend` (idle timer or `mac_vm_control`/`linux_vm_control`). CPU is stopped, so
    /// the meters are replaced by a "Suspended" indicator. `toDisk` distinguishes the two suspend modes:
    /// `true` = state saved to disk and the RAM + concurrency slot freed (the default); `false` = the
    /// RAM-pause fallback (state frozen in host RAM, slot still held).
    case suspended(toDisk: Bool)
    /// Thawing back from a suspend right now (resume in flight) — shown as "Resuming…".
    case resuming

    /// Whether the guest is frozen (CPU stopped). `resuming` is deliberately *not* suspended: it's on
    /// its way back to live, so it sorts and reads with the active guests.
    public var isSuspended: Bool {
        if case .suspended = self { return true }
        return false
    }
}

public struct ControlVMEntry: Identifiable, Sendable, Equatable {
    /// The session this VM belongs to, when it maps to a live controller — drives "Observe". `nil`
    /// for a running VM whose session isn't loaded (still listed, just not observable from here).
    public let sessionID: SessionID?
    /// The opaque (randomized) VM name the runtime uses — the row's tooltip, not its title.
    public let name: String
    /// The session's friendly title, or a generic fallback when it can't be mapped.
    public let title: String
    /// Which guest OS this VM boots — rendered as the row's "macOS"/"Linux" subtext.
    public let os: GuestOS
    /// Where this guest sits in its lifecycle — booting, running, suspended (frozen in RAM), or
    /// resuming (thawing back). Drives the row's status dot, subtext, and whether the live meters or a
    /// paused-state indicator is shown.
    public let status: ControlVMStatus
    /// Live CPU/RAM of the running guest, best-effort. `nil` until the first probe lands (or when a
    /// probe fails), so the meters appear once there's a real reading rather than showing zeros.
    public let usage: MacVMResourceSample?
    /// A short activity note replacing the plain boot/OS subtext for a **system-managed** VM (e.g.
    /// "Installing apps…" on the base image booted to inject user apps). `nil` for an ordinary
    /// per-session guest, whose subtext is just its OS + boot status.
    public let detail: String?
    /// Whether the user may stop this VM from the panel. `false` for a system-managed VM the app is
    /// driving itself (the base-image maintenance boot), where a manual stop mid-op would tear the
    /// base disk; such rows show no Stop/Observe controls.
    public let stoppable: Bool

    public var id: String { name }

    /// Short human label for the guest OS — the row's subtext ("macOS" / "Linux").
    public var kindLabel: String {
        switch os {
        case .macOS: return "macOS"
        case .linux: return "Linux"
        }
    }

    public init(
        sessionID: SessionID?, name: String, title: String, os: GuestOS, status: ControlVMStatus,
        usage: MacVMResourceSample?, detail: String? = nil, stoppable: Bool = true
    ) {
        self.sessionID = sessionID
        self.name = name
        self.title = title
        self.os = os
        self.status = status
        self.usage = usage
        self.detail = detail
        self.stoppable = stoppable
    }
}

/// Everything the Control sidebar panel renders, gathered in one call so the view polls a single
/// `@MainActor` entry point (`AppStore.controlSnapshot()`).
public struct ControlSnapshot: Sendable, Equatable {
    public let container: ControlContainerInfo
    public let autoship: [AutoshipEntry]
    public let locks: LockQueueSnapshot
    public let activity: [GitInterceptorEvent]
    /// The non-git command feed: `grep`/`cat`/`find`/`npm`/… the interceptor observed, newest-first.
    public let commands: [CommandInterceptorEvent]
    /// The per-session guest VMs currently running, with status + resource usage. Empty when the host
    /// can't run guests or none are up.
    public let vms: [ControlVMEntry]
    /// User-configured MCP servers currently known to the host bridge and container runtime.
    public var mcpServers: [MCPServerStatus] = []

    public init(
        container: ControlContainerInfo, autoship: [AutoshipEntry],
        locks: LockQueueSnapshot, activity: [GitInterceptorEvent],
        commands: [CommandInterceptorEvent] = [], vms: [ControlVMEntry] = [],
        mcpServers: [MCPServerStatus] = []
    ) {
        self.container = container
        self.autoship = autoship
        self.locks = locks
        self.activity = activity
        self.commands = commands
        self.vms = vms
        self.mcpServers = mcpServers
    }
}

import Foundation
import HydrangeaCore

// Host-side registration of Nucleic's platform tools (platform plan A2, slice P3): `host_exec`,
// `copy_artifact`, the macOS and Linux VM tools (`*_vm_exec`, `*_vm_computer`,
// `*_vm_computer_batch`, `mac_vm_request_operator`, `mac_vm_clear_notifications`, `*_vm_control`),
// `linux_container`, and `nucleic_monitor`.
//
// This used to be the second half of `ClaudeCodeBackend`: the Codex, Grok and ACP backends each built a
// hidden Claude backend only to reach it. The handlers moved here unchanged. What changed is who owns
// them: one `NucleicPlatformTools` per session holds the grant flags, in-flight commands, scratch
// containers and armed monitors that used to be fields of the Claude actor, and it registers the tools
// on whichever approval server the caller hands it. `ClaudeCodeBackend.registerPlatformTools` delegates
// here today (the nested runtimes call that unchanged), and `NucleicToolEndpoint.lease` registers the
// same tools through the same type and advertises them in `ToolEndpointLease.tools`, which is what a
// plugin consumes once P5 stops nesting.
//
// The handlers reach the rest of the app through the values below (`Configuration`, `Run`, `RunLink`)
// and through three closures: `emit` (transcript events, in order), `cancelRun` (the user chose "cancel
// the run" on one of the tools' approval cards) and `shellReport` (hydrashell events from a scratch
// container). None of them names a backend.

// MARK: - Run values

/// The run values the platform tools need that the lease request does not already carry. A backend
/// that leases an endpoint sets this key on the request's `extensions`; ``NucleicPlatformToolRun``
/// reads it back. Plain `Sendable` data, so an SDK-owned endpoint can fill the same key.
public struct PlatformToolRunScope: Sendable, Equatable {
    /// The run's worktree on the host.
    public var worktree: WorktreePath
    /// The chat is in auto-approve mode (`host_exec` consults it only when the user extended Auto).
    public var autoApprove: Bool
    /// Nobody watches this run's transcript (an Orchestra supervisor or a machine-spawned worker), so a
    /// confirmed-wedged host command is reaped without an alert. Resolved by the caller from its
    /// run, the way `RunSpec.isUnattendedOrchestraRun` does for a `RunSpec`.
    public var unattended: Bool

    public init(worktree: WorktreePath, autoApprove: Bool, unattended: Bool = false) {
        self.worktree = worktree
        self.autoApprove = autoApprove
        self.unattended = unattended
    }

    public init(_ run: RunSpec) {
        self.init(
            worktree: run.worktree, autoApprove: run.autoApprove,
            unattended: run.isUnattendedOrchestraRun)
    }
}

public enum PlatformToolRunScopeKey: RunExtensionKey {
    public static let defaultValue: PlatformToolRunScope? = nil
}

extension RunExtensions {
    /// This extension bag with the platform tools' run scope set, for a lease request built from `run`.
    public func withPlatformToolRunScope(_ scope: PlatformToolRunScope) -> RunExtensions {
        var copy = self
        copy[PlatformToolRunScopeKey.self] = scope
        return copy
    }
}

/// Everything the registration reads off a run, as one value, so the same registration serves a
/// backend's own `RunSpec` and a lease request. The property names are the `RunSpec` names, which is
/// what keeps the registration code below identical to what it was on the Claude actor.
struct NucleicPlatformToolRun: Sendable {
    var sessionID: SessionID
    var worktree: WorktreePath
    var container: ContainerSpec?
    var autoApprove: Bool
    /// No one is watching the run's transcript: a confirmed-wedged host command is reaped without an
    /// alert (``NucleicPlatformTools/reportHostStall``).
    var unattended: Bool
    var allowHostExec: Bool
    var allowMacVMExec: Bool
    var allowMacVMComputer: Bool
    var allowLinuxVMExec: Bool
    var allowLinuxVMComputer: Bool
    var allowAgentContainers: Bool
    var vmShareRoots: [String]
    var monitorEventSink: MonitorEventSink?
    /// The container the run executes in, once it is up (the monitor's spawn context).
    var activeContainerName: String?

    init(_ run: RunSpec, activeContainerName: String? = nil) {
        self.sessionID = run.sessionID
        self.worktree = run.worktree
        self.container = run.container
        self.autoApprove = run.autoApprove
        self.unattended = run.isUnattendedOrchestraRun
        self.allowHostExec = run.allowHostExec
        self.allowMacVMExec = run.allowMacVMExec
        self.allowMacVMComputer = run.allowMacVMComputer
        self.allowLinuxVMExec = run.allowLinuxVMExec
        self.allowLinuxVMComputer = run.allowLinuxVMComputer
        self.allowAgentContainers = run.allowAgentContainers
        self.vmShareRoots = run.vmShareRoots
        self.monitorEventSink = run.monitorEventSink
        self.activeContainerName = activeContainerName
    }

    /// The run as a lease request describes it. A run in a container reads the container's spec; the
    /// worktree and auto-approve flag come from ``PlatformToolRunScopeKey``.
    init(_ request: ToolEndpointRequest) {
        let scope = request.extensions[PlatformToolRunScopeKey.self]
        self.sessionID = request.sessionID
        self.worktree = scope?.worktree ?? ""
        switch request.placement {
        case .container(let spec): self.container = spec
        case .host: self.container = nil
        case .vm: self.container = nil
        }
        self.autoApprove = scope?.autoApprove ?? false
        // Resolved by the caller into the scope (a `RunSpec` fills it from `isUnattendedOrchestraRun`),
        // so the endpoint never reads Orchestra keys to decide how a hang is handled.
        self.unattended = scope?.unattended ?? false
        self.allowHostExec = request.grants.hostExec
        self.allowMacVMExec = request.grants.macVMExec
        self.allowMacVMComputer = request.grants.macVMComputer
        self.allowLinuxVMExec = request.grants.linuxVMExec
        self.allowLinuxVMComputer = request.grants.linuxVMComputer
        self.allowAgentContainers = request.grants.agentContainers
        self.vmShareRoots = request.grants.vmShareRoots
        self.monitorEventSink = request.extensions[MonitorEventSinkKey.self]
        self.activeContainerName = nil
    }
}

/// What the `host_exec` gate needs from the run it was registered for.
struct HostExecRunScope: Sendable {
    /// The run's worktree on the host (files inside it are judged by git).
    var worktree: WorktreePath
    /// Nobody watches this run, so an agent-code card is denied after a timeout.
    var unattended: Bool
    /// Where a refused command may run instead.
    var sandboxes: HostExecPolicy.AgentSandboxes
}

/// The limits the handlers read from the backend's `Configuration`.
struct NucleicPlatformToolConfiguration: Sendable {
    var hostCommandTimeoutNanos: UInt64
    var containerCommandTimeoutNanos: UInt64
    var processStallConfig: ProcessStallConfig
    var now: @Sendable () -> Date
    /// Decides which files a `host_exec` command would execute are the agent's own code.
    var agentCodeProvenance: any HostExecProvenanceChecking
    /// How long an unattended chat's agent-code card waits before it is denied.
    var unattendedAgentCodeTimeout: Duration

    init(
        hostCommandTimeoutNanos: UInt64 = 30 * 60 * 1_000_000_000,
        containerCommandTimeoutNanos: UInt64 = 30 * 60 * 1_000_000_000,
        processStallConfig: ProcessStallConfig = .default,
        now: @escaping @Sendable () -> Date = { Date() },
        agentCodeProvenance: any HostExecProvenanceChecking = HostExecProvenance.live(),
        unattendedAgentCodeTimeout: Duration = HostExecPolicy.unattendedAgentCodeTimeout
    ) {
        self.hostCommandTimeoutNanos = hostCommandTimeoutNanos
        self.containerCommandTimeoutNanos = containerCommandTimeoutNanos
        self.processStallConfig = processStallConfig
        self.now = now
        self.agentCodeProvenance = agentCodeProvenance
        self.unattendedAgentCodeTimeout = unattendedAgentCodeTimeout
    }

    init(_ configuration: ClaudeCodeBackend.Configuration) {
        self.init(
            hostCommandTimeoutNanos: configuration.hostCommandTimeoutNanos,
            containerCommandTimeoutNanos: configuration.containerCommandTimeoutNanos,
            processStallConfig: configuration.processStallConfig, now: configuration.now)
    }
}

/// The run's control endpoint, for the tools that spawn a shell under hydrashell or hand a scratch
/// container the live control socket. A host run has a loopback endpoint, a containerized run a
/// relayed socket path, and a run served by a nested runtime has neither.
struct NucleicPlatformToolRunLink: Sendable {
    var server: MCPApprovalServer?
    var token: String?
    var hostControlEndpoint: (host: String, port: UInt16, token: String)?
    var hostShellSocketPath: String?

    init(
        server: MCPApprovalServer? = nil, token: String? = nil,
        hostControlEndpoint: (host: String, port: UInt16, token: String)? = nil,
        hostShellSocketPath: String? = nil
    ) {
        self.server = server
        self.token = token
        self.hostControlEndpoint = hostControlEndpoint
        self.hostShellSocketPath = hostShellSocketPath
    }
}

// MARK: - Platform tools

/// One session's host-side platform tools. See the file header.
actor NucleicPlatformTools {

    /// In-flight host `host_exec` command handles, keyed by a monotonic id. Tracked so Stop
    /// (``interrupt``) and session teardown (``shutdown``) can reap a running host build/test — and
    /// its whole process tree — instead of leaving it orphaned on the shared host (see ``runOnHost``).
    /// VM/SSH exec runs in a disposable guest, where abandoning the wait (Skip) is the right
    /// behavior and the guest is torn down wholesale. Scratch-container exec is tracked separately
    /// below because it shares this session's lifetime but uses guest-group termination.
    private var inFlightHostHandles: [UInt64: any ProcessHandle] = [:]
    private var hostCommandSeq: UInt64 = 0
    /// In-flight `linux_container exec` handles. Kept separate from host handles because a guest
    /// handle's `sendSignal` already targets its process group; applying the host pid-tree walker to
    /// its guest pid could signal an unrelated macOS process with the same numeric pid.
    private var inFlightContainerHandles: [UInt64: any ProcessHandle] = [:]
    private var containerCommandSeq: UInt64 = 0
    /// Host command handles for which a "looks hung" alert is currently live in the transcript, keyed
    /// by the alert's stall id. Lets the user's Kill button (routed through ``resolveProcessStall``)
    /// find and tree-kill exactly that command. An entry exists only between the alert firing and its
    /// resolution (kill/dismiss/exit/resume).
    private var stalledHostHandles: [String: any ProcessHandle] = [:]
    /// Container counterpart to ``stalledHostHandles``. The shared stall-resolution UI routes by
    /// UUID; keeping the maps separate preserves the correct termination primitive for each kind.
    private var stalledContainerHandles: [String: any ProcessHandle] = [:]
    /// Whether a confirmed hang should be reaped without asking. Set per run from the run's
    /// `unattended` value (``PlatformToolRunScope/unattended``): an Orchestra supervisor and its machine-spawned workers
    /// have no one watching their transcript, so the Kill button would go unanswered and the wedged
    /// command would hold the fan-out until the wall-clock ceiling. Ordinary chats keep the
    /// interactive alert (Kill / keep waiting) — a human is right there to judge it.
    private var autoKillStalledPlatformCommands = false
    /// Why hang detection killed a platform command. The transcript note tells the user what
    /// happened, but the owning tool call must carry the same fact back to the agent; otherwise it
    /// sees only a signal-based exit and is liable to retry the exact command that just wedged.
    private enum StallKillSource: Sendable, Equatable {
        case user
        case unattended
    }
    /// Stall kills awaiting consumption by the ``runOnHost`` / container-exec call that owns them.
    /// User-button and unattended kills share this path so every hang-detection termination produces
    /// a failed tool result with actionable context, regardless of provider.
    private var killedHostStalls: [String: StallKillSource] = [:]
    private var killedContainerStalls: [String: StallKillSource] = [:]
    /// Set once the user picks "Allow for this session" on a `host_exec` prompt, so further host
    /// commands this session run without re-prompting (HOST_EXEC). Auto-approve never sets this —
    /// only an explicit user choice does. Persists across turns (actor lives for the session).
    private var hostExecSessionGranted = false
    /// When this session's tools came up. A file outside the worktree that changed after this is
    /// treated as the agent's own code by the `host_exec` agent-code check (``HostExecProvenance``).
    private let hostExecWatchStart: Date
    /// As ``hostExecSessionGranted``, for `mac_vm_exec` — set when the user picks "Allow for this
    /// session" on a macOS-VM prompt, so further in-VM commands run without re-prompting.
    private var macVMExecSessionGranted = false
    /// Whether this session opted into computer use (`run.allowMacVMComputer`). Drives whether the
    /// session's VM boots **computer-use-capable** (main queue + a host-side surface for SIP-free
    /// capture/input) — set for BOTH the exec and computer specs so the VM boots consistently
    /// regardless of which tool touches it first.
    private var macVMComputerAllowed = false
    /// Name of the macOS VM the current session booted for `mac_vm_exec` (for the `finished` callback).
    private var activeMacVMName: String?
    /// As ``macVMExecSessionGranted``, for `linux_vm_exec`.
    private var linuxVMExecSessionGranted = false
    /// Whether this session opted into Linux-VM computer use (`run.allowLinuxVMComputer`) — set for
    /// both the Linux exec and computer specs so the Linux VM boots computer-use-capable consistently.
    private var linuxVMComputerAllowed = false
    /// Name of the Linux VM the current session booted (for the `finished` callback).
    private var activeLinuxVMName: String?
    /// Background poller that keeps the Hydrashell Viewer current while a VM is running (docs/HYDRASHELL.md
    /// §6.2). Started the first time this session activates a VM; cancelled on ``shutdown()``.
    private var vmShellDrainTask: Task<Void, Never>?
    /// How often the poller drains a running VM's hydrashell spool. hydrashell flushes to the spool every 500 ms,
    /// so a 1 s poll keeps the viewer within about a second of the guest without making the drain
    /// chatty (an empty spool answers immediately).
    static let vmShellDrainIntervalNanos: UInt64 = 1_000_000_000
    /// The throwaway containers this session created via `linux_container`, keyed by logical name,
    /// so `list` can enumerate them and `exec` can re-ensure one that idle-stopped between calls.
    private var agentContainerSpecs: [String: ContainerSpec] = [:]
    /// Where `linux_container exec` goes when another device lends the workspace (C5 P10); nil, or a
    /// router that answers nil, runs the command here.
    private var leasedContainerExec: LeasedContainerExecRouter?

    func bindLeasedContainerExec(_ router: LeasedContainerExecRouter?) {
        leasedContainerExec = router
    }

    /// Where `mac_vm_exec` / `linux_vm_exec` go when another device lends the guest (C5 §8.20); nil,
    /// or a router that answers nil, runs the command in this Mac's own VM as before.
    private var leasedVMExec: LeasedVMExecRouter?

    func bindLeasedVMExec(_ router: LeasedVMExecRouter?) {
        leasedVMExec = router
    }

    /// A `mac_vm_exec` / `linux_vm_exec` on a leased guest, or nil to run it in this Mac's VM: no
    /// router, a long-running command (a detached process outlives the call and stays with the VM
    /// that started it), or no lender to ask. `refused` says this Mac already tried to boot the VM and
    /// was turned away for capacity, so the lender is the way out.
    private func leasedVMExecReply(
        _ call: MCPApprovalServer.MacVMExecCall, guestOS: WorkspaceGuestOS, vmName: String,
        workdir: String, refused: Bool
    ) async -> MCPApprovalServer.MacVMExecReply? {
        guard !call.longRunning, let route = leasedVMExec, let sid = sessionID else { return nil }
        let argv = guestOS == .macOS
            ? ["/bin/zsh", "-c", call.command] : ["/bin/sh", "-c", call.command]
        do {
            guard let handle = try await route(LeasedVMExec(
                session: sid, guestOS: guestOS, logicalName: vmName, cpus: MacVMSettings.vmCPUs,
                memoryGiB: MacVMSettings.vmMemoryGiB, workdir: workdir, argv: argv,
                localRefused: refused))
            else { return nil }
            return await runLeasedVMExec(
                handle, label: guestOS == .macOS ? "macOS VM" : "Linux VM",
                timeoutNanos: configuration.hostCommandTimeoutNanos)
        } catch {
            return .denied(message: "Leased workspace error: \(String(describing: error))")
        }
    }

    /// Wait for a leased VM command like a local one: tracked for Stop/shutdown, capped like
    /// `host_exec`, bounded by the per-call deadline, and carrying the lease's completion note (a
    /// pending or parked write-back) after its output.
    private func runLeasedVMExec(
        _ handle: any ProcessHandle, label: String, timeoutNanos: UInt64
    ) async -> MCPApprovalServer.MacVMExecReply {
        containerCommandSeq += 1
        let commandID = containerCommandSeq
        inFlightContainerHandles[commandID] = handle
        defer { inFlightContainerHandles[commandID] = nil }
        async let out = Self.collect(handle.stdoutLines)
        async let err = Self.collect(handle.stderrLines)
        guard await handle.waitForExit(within: max(1, timeoutNanos)) else {
            await handle.terminate()
            let (stdout, stderr) = await (out, err)
            let seconds = max(1, timeoutNanos / 1_000_000_000)
            let note = "… leased \(label) command exceeded its \(seconds)s execution timeout and was "
                + "terminated. Re-run with a narrower scope if it legitimately needs longer."
            return .ran(exitCode: -1, stdout: stdout, stderr: stderr.isEmpty ? note : stderr + "\n" + note)
        }
        let completion = await WorkspaceCommandCompletion.wait(for: handle)
        let (stdout, childStderr) = await (out, err)
        let note = NucleicWorkspaceExec.completionNote(completion.note)
        return .ran(
            exitCode: completion.exitCode, stdout: stdout,
            stderr: note.map { childStderr.isEmpty ? $0 : childStderr + "\n" + $0 } ?? childStderr)
    }
    // MARK: - Monitor state (nucleic_monitor)

    /// The maximum number of `nucleic_monitor` watches a session may run at once — a backstop so a
    /// runaway loop of arm calls can't spawn unbounded background processes.
    static let maxConcurrentMonitors = 8
    /// Per-monitor cap on delivered events before the watch is auto-stopped, mirroring the native
    /// tool's "monitors that produce too many events are automatically stopped" guard. Each event is
    /// a full agent turn here, so an over-chatty monitor is both expensive and useless.
    static let maxMonitorEvents = 200
    /// How long lines are coalesced before one delivery, so a burst of output becomes a single turn
    /// rather than one turn per line (delivery is far costlier here than the native in-session notice).
    static let monitorCoalesceNanos: UInt64 = 400_000_000
    /// Once a bounded monitor is past its `timeout_ms` age, how long the watched process must ALSO be
    /// output-silent and resource-quiet (under ``ProcessStallConfig``'s CPU and disk-I/O thresholds)
    /// before the watch is reaped. The age alone never stops a monitor: a build that simply takes longer
    /// than the bound is still working, and killing its tree there is the bug this guards against.
    /// Only used when the handle's pid is host-samplable; see ``beginMonitorStallWatch(id:ageNanos:)``.
    static let monitorStallIdleNanos: UInt64 = 60 * 1_000_000_000
    /// How often a `host_exec` command that outlived ``Configuration/hostCommandTimeoutNanos`` is
    /// re-examined. Past the ceiling the command is spared for as long as it keeps working, so the
    /// stall verdict is polled on this cadence rather than granting it another whole ceiling.
    static let hostStallRecheckNanos: UInt64 = 5 * 60 * 1_000_000_000
    /// Per-call bounds advertised by `linux_container exec`. The default is configurable (and tests
    /// intentionally use a shorter value), while agent-supplied values stay between one second and
    /// six hours so a malformed call cannot recreate an effectively unbounded wait.
    static let containerCommandMinTimeoutMillis = 1_000
    static let containerCommandMaxTimeoutMillis = 6 * 60 * 60 * 1_000
    /// How long an administrative monitor notice waits for a real event to carry it before it is
    /// delivered on its own. Long enough that a live watch's next event usually collects it for free;
    /// short enough that an agent waiting on a watch that already ended isn't left guessing.
    static let monitorNoticeParkNanos: UInt64 = 5 * 60 * 1_000_000_000

    /// How to spawn a monitor's command so it runs in the SAME environment as the agent's Bash tool:
    /// inside the session's container when sandboxed, else on the host worktree. Captured at run
    /// start (mirrors how `host_exec` captures its `workdir`) and reused for every monitor armed this
    /// session — the container is session-lifetime, so its name stays valid across turns.
    private struct MonitorSpawnContext: Sendable {
        /// Logical container name, or nil for a host run.
        let containerName: String?
        /// The session container's spec (nil for a host run), so a monitor can hold its own activity
        /// ref and keep the box alive past the arming turn (it would otherwise idle-stop and kill the
        /// watch).
        let cspec: ContainerSpec?
        let workdir: String
        let env: [String: String]
        let uid: Int?
        let gid: Int?
    }
    /// Where one armed monitor's command actually runs. Defaults to the session's Bash environment
    /// (``MonitorSpawnContext``) and is redirected to an agent-created `linux_container` box when the
    /// call names one — the box the work being watched is running in, which the watch must therefore
    /// also hold alive.
    private struct MonitorTarget: Sendable {
        /// Logical container name, or nil to spawn on the host worktree.
        let containerName: String?
        /// Spec for the activity ref that keeps this container off its idle timer for the watch's life.
        let cspec: ContainerSpec?
        let workdir: String
        let env: [String: String]
        let uid: Int?
        let gid: Int?
        init(
            containerName: String?, cspec: ContainerSpec?, workdir: String, env: [String: String],
            uid: Int?, gid: Int?
        ) {
            self.containerName = containerName
            self.cspec = cspec
            self.workdir = workdir
            self.env = env
            self.uid = uid
            self.gid = gid
        }
        /// The session's own environment — the default target.
        init(ctx: MonitorSpawnContext) {
            self.init(
                containerName: ctx.containerName, cspec: ctx.cspec, workdir: ctx.workdir,
                env: ctx.env, uid: ctx.uid, gid: ctx.gid)
        }
    }
    /// A monitor's event source: a spawned process (its stdout lines) or a WebSocket (its inbound
    /// text frames). The WebSocket case is Darwin-only — NucleicCore also builds for the Linux
    /// runner, where `URLSessionWebSocketTask` rides libcurl's absent experimental WS (the mesh uses
    /// SwiftNIO there instead), so a `ws` monitor is refused on Linux with a clear fallback.
    private enum MonitorSource {
        case process(any ProcessHandle)
        #if canImport(Darwin)
        case webSocket(URLSessionWebSocketTask)
        #endif
    }
    /// One armed monitor's live state. Held across turns (the watch outlives the ephemeral CLI turn
    /// that armed it) and torn down only on stop/exit/timeout or session ``shutdown()``.
    private final class MonitorRun {
        let source: MonitorSource
        /// Whether the source is a WebSocket (for end-note wording).
        let isWebSocket: Bool
        let description: String
        /// Container whose activity ref this monitor holds (nil for a host / WebSocket run), balanced
        /// once on end.
        let pinnedContainerName: String?
        var task: Task<Void, Never>?
        /// The bounded watch's age timer, and after it lapses the follow-on idle re-check (WebSocket
        /// sources). Cancelled exactly once, when the monitor is claimed by an end path.
        var deadlineTask: Task<Void, Never>?
        /// Armed only once a bounded process monitor is past its age, to decide whether it is genuinely
        /// wedged or merely slow. Nil until then, and for persistent / WebSocket monitors.
        var stallMonitor: ProcessStallMonitor?
        var pending: [String] = []
        var flushScheduled = false
        var delivered = 0
        var stopped = false
        var containerReleased = false
        /// When this monitor last produced an event. The liveness signal for a WebSocket source, which
        /// has no process to sample; a process source uses its handle's own activity clock instead.
        var lastEventNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
        init(
            source: MonitorSource, isWebSocket: Bool, description: String,
            pinnedContainerName: String?
        ) {
            self.source = source
            self.isWebSocket = isWebSocket
            self.description = description
            self.pinnedContainerName = pinnedContainerName
        }
    }
    /// The latest run's event sink — re-supplied each turn (the CLI doesn't persist `--allowedTools`
    /// across `--resume`, so every turn re-registers). A monitor armed in an earlier turn delivers
    /// through whatever sink the current turn installed; all sinks target the same session.
    private var monitorEventSink: MonitorEventSink?
    /// How to spawn monitor commands for this session; set at run start when the tool is registered.
    private var monitorSpawnContext: MonitorSpawnContext?
    /// Armed monitors by id. Survives `teardownRun()`; cleared only on ``shutdown()``.
    private var activeMonitors: [String: MonitorRun] = [:]
    private var monitorSeq: UInt64 = 0
    /// Administrative notices (a watch ended / was stopped) parked until a real monitor event can carry
    /// them, so they don't each buy an agent turn to say nothing. See ``deliverMonitorNotice(_:label:)``.
    private var pendingMonitorNotices: [String] = []
    /// The watch label the parked notices are delivered under if the backstop has to send them alone.
    private var pendingMonitorNoticeLabel: String?
    /// Backstop that delivers parked notices when no real event turns up to carry them.
    private var pendingNoticeTask: Task<Void, Never>?

    // MARK: - Collaborators and run state
    //
    // What the handlers below used to read off `ClaudeCodeBackend`'s own fields, under the same names.

    private let configuration: NucleicPlatformToolConfiguration
    private let processHost: ProcessHost
    private let containerManager: ContainerManager?
    private let macVMManager: MacVMManager?
    private let conflictCoordinator: ConflictCoordinator?
    private let approvals: ApprovalCoordinator
    private let streamEmit: @Sendable (AgentEvent.Kind, String?) -> Void
    private var cancelRunHandler: @Sendable () async -> Void
    private var shellReportHandler: @Sendable ([MCPApprovalServer.ShellReportCall]) async -> Void
    /// Where events go when another provider's backend nests these tools (its own stream), instead of
    /// ``streamEmit``.
    private var eventSink: (@Sendable (AgentEvent.Kind, String?) -> Void)?
    private var sessionID: SessionID?
    /// Whether the current run is in auto-approve mode (set per run).
    private var autoApprove = false
    /// The user stopped the run, or one of these tools was told to cancel it. Read by the host-command
    /// queue so a Stop never leaves a phantom waiter. Reset when a run begins.
    private var interruptRequested = false
    private var runServer: MCPApprovalServer?
    private var serverToken: String?
    /// The live run's loopback control endpoint (host, port, bearer token); host runs only.
    private var hostControlEndpoint: (host: String, port: UInt16, token: String)?
    /// A containerized run's control socket **host path**; also set lazily for a scratch container.
    private var hostShellSocketPath: String?

    init(
        configuration: NucleicPlatformToolConfiguration,
        processHost: ProcessHost,
        containerManager: ContainerManager?,
        macVMManager: MacVMManager?,
        conflictCoordinator: ConflictCoordinator?,
        approvals: ApprovalCoordinator,
        emit: @escaping @Sendable (AgentEvent.Kind, String?) -> Void,
        cancelRun: @escaping @Sendable () async -> Void,
        shellReport: @escaping @Sendable ([MCPApprovalServer.ShellReportCall]) async -> Void
    ) {
        self.configuration = configuration
        self.hostExecWatchStart = configuration.now()
        self.processHost = processHost
        self.containerManager = containerManager
        self.macVMManager = macVMManager
        self.conflictCoordinator = conflictCoordinator
        self.approvals = approvals
        self.streamEmit = emit
        self.cancelRunHandler = cancelRun
        self.shellReportHandler = shellReport
    }

    /// A nested runtime (Codex, Grok, ACP) serves these tools for an agent it runs itself: events go to
    /// its stream through `eventSink`.
    func configure(
        sessionID: SessionID, autoApprove: Bool,
        eventSink: (@Sendable (AgentEvent.Kind, String?) -> Void)?
    ) {
        self.sessionID = sessionID
        self.autoApprove = autoApprove
        self.eventSink = eventSink
    }

    /// A new lease on this session's tools supplies its own cancel and shell-report callbacks (the
    /// per-turn plugin that holds the lease changes between turns; this actor and its monitors do not).
    func bind(
        cancelRun: @escaping @Sendable () async -> Void,
        shellReport: @escaping @Sendable ([MCPApprovalServer.ShellReportCall]) async -> Void
    ) {
        cancelRunHandler = cancelRun
        shellReportHandler = shellReport
    }

    /// A containerized run's relayed control socket, once the workspace port has bound it (after the
    /// lease was taken). Host shells and scratch containers read it for hydrashell observation.
    func setHostShellSocketPath(_ path: String?) {
        hostShellSocketPath = path
    }

    /// A run begins: its session, its auto-approve mode, and a clean interrupt flag.
    func beginRun(sessionID: SessionID, autoApprove: Bool) {
        self.sessionID = sessionID
        self.autoApprove = autoApprove
        self.interruptRequested = false
    }

    /// The user pressed Stop on the run.
    func noteStopRequested() { interruptRequested = true }

    /// An armed `nucleic_monitor` watch is live (the run's turn ends `waitingOnBackground`).
    var hasArmedMonitors: Bool { !activeMonitors.isEmpty }

    /// `nucleic_monitor` is wired for this session, so the native `Monitor` is steered to it.
    var hasMonitorSink: Bool { monitorEventSink != nil }

    /// Stop the VM hydrashell-spool poller (session shutdown).
    func stopVMShellDrain() {
        vmShellDrainTask?.cancel()
        vmShellDrainTask = nil
    }

    private func emit(_ kind: AgentEvent.Kind, nativeType: String?) {
        if let eventSink {
            eventSink(kind, nativeType)
            return
        }
        streamEmit(kind, nativeType)
    }

    /// The user chose "cancel the run" on one of these tools' approval cards.
    private func cancelRun() async { await cancelRunHandler() }

    private func handleShellReport(_ calls: [MCPApprovalServer.ShellReportCall]) async {
        await shellReportHandler(calls)
    }

    // MARK: - Registration

    /// Register the host, VM, computer-use, lifecycle, and disposable-container MCP tools.
    func register(
        on server: MCPApprovalServer, token: String, run: NucleicPlatformToolRun,
        link: NucleicPlatformToolRunLink
    ) async {
        runServer = link.server
        serverToken = link.token
        hostControlEndpoint = link.hostControlEndpoint
        hostShellSocketPath = link.hostShellSocketPath
        // Hang policy for this run's host commands: an unattended Orchestra run (supervisor or
        // machine-spawned worker) reaps a confirmed-wedged command itself rather than raising an
        // alert no one is there to answer. Refreshed every run, so a chat that leaves Orchestra
        // mode goes back to the interactive alert on its next turn.
        autoKillStalledPlatformCommands = run.unattended
        // Purpose-built host-file import. The handler is a one-off user gate and can only write
        // below this run's worktree; it never grants the agent a host shell. Whether a run is
        // sandboxed and whether it may use host execution are captured with the run (as the
        // worktree is): they decide whether an Auto chat still sees the card (`CopyArtifactGate`).
        await server.registerCopyArtifact(token: token) { [weak self] call in
            guard let self else { return .denied(message: "Session terminated") }
            return await self.handleCopyArtifactCall(
                call, worktree: run.worktree, runsInSandbox: run.container != nil,
                hostExecAllowed: run.allowHostExec)
        }
        // Host-exec bridge (HOST_EXEC): when this run opts in, expose the `host_exec`
        // tool. Its handler is the sole gate — the policy refusals, then an approval (or Auto),
        // then the command runs on the host outside the container.
        if run.allowHostExec {
            let workdir = run.container?.workdir ?? run.worktree
            let scope = HostExecRunScope(
                worktree: run.worktree, unattended: run.unattended,
                sandboxes: HostExecPolicy.AgentSandboxes(
                    runsInContainer: run.container != nil,
                    scratchContainers: run.allowAgentContainers && containerManager != nil,
                    linuxVM: run.allowLinuxVMExec && macVMManager != nil,
                    macVM: run.allowMacVMExec && macVMManager != nil))
            await server.registerHostExec(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleHostExecCall(call, workdir: workdir, scope: scope)
            }
        }
        // macOS-VM bridge: when this run opts in AND a VM manager is wired, expose `mac_vm_exec`.
        // Its handler is the sole gate (every call surfaces an approval, never auto-approved) and,
        // once granted, boots/reuses this session's isolated macOS VM and runs the command through
        // its vsock agent — the Mac-native, per-agent alternative to shared-host `host_exec`.
        // What every VM tool of THIS run selects its shares from (H3, 3.8), captured here and handed to each handler by
        // its own closure: never an actor-wide value another run's registration may have replaced since.
        let vmShareInputs = VMShareInputs(run)
        if run.allowMacVMExec, macVMManager != nil {
            await server.registerMacVMExec(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleMacVMExecCall(call, shareInputs: vmShareInputs)
            }
        }
        // macOS-VM computer-use bridge: when opted in, expose `mac_vm_computer` so the agent can
        // see and drive the VM's GUI. Actions run in the VM sandbox and are NOT per-action gated.
        macVMComputerAllowed = run.allowMacVMComputer
        if run.allowMacVMComputer, macVMManager != nil {
            await server.registerMacVMComputer(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleMacVMComputerCall(call, shareInputs: vmShareInputs)
            }
            // Batch sibling: run an ordered sequence of computer-use actions in one call.
            await server.registerMacVMComputerBatch(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleMacVMComputerBatchCall(call, shareInputs: vmShareInputs)
            }
            // macOS-VM operator-assist bridge: rides on computer-use (the interactive host-side
            // surface only exists for a computer-use VM). Its handler is the sole gate — every
            // `mac_vm_request_operator` call surfaces an approval (never auto-approved) and, once
            // the user accepts, hands them an interactive viewer to operate the VM by hand.
            await server.registerMacVMOperator(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleMacVMOperatorCall(call, shareInputs: vmShareInputs)
            }
            // macOS-VM notification-clearing bridge: rides on computer-use (only meaningful when the
            // agent is looking at the VM's screen). Not gated — a fixed `killall NotificationCenter`
            // against the agent's own disposable VM.
            await server.registerMacVMClearNotifications(token: token) { [weak self] _ in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleMacVMClearNotificationsCall(shareInputs: vmShareInputs)
            }
        }
        // macOS-VM lifecycle bridge: expose `mac_vm_control` whenever this session can use the
        // macOS VM at all (exec or computer-use), so the agent can stop/suspend/resume/restart/kill
        // the VM it booted. Not gated — it only manages the agent's own disposable VM.
        if (run.allowMacVMExec || run.allowMacVMComputer), macVMManager != nil {
            await server.registerMacVMControl(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleMacVMControlCall(call, shareInputs: vmShareInputs)
            }
        }
        // Linux-VM bridge: exposes `linux_vm_exec` — this session's own isolated Linux VM (the
        // lighter, faster-booting sibling of the macOS VM), for Linux dev work a container can't do.
        if run.allowLinuxVMExec, macVMManager != nil {
            await server.registerLinuxVMExec(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleLinuxVMExecCall(call, shareInputs: vmShareInputs)
            }
        }
        // Linux-VM computer-use bridge: exposes `linux_vm_computer` (GUI over the Linux VM).
        linuxVMComputerAllowed = run.allowLinuxVMComputer
        if run.allowLinuxVMComputer, macVMManager != nil {
            await server.registerLinuxVMComputer(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleLinuxVMComputerCall(call, shareInputs: vmShareInputs)
            }
            // Batch sibling: run an ordered sequence of computer-use actions in one call.
            await server.registerLinuxVMComputerBatch(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleLinuxVMComputerBatchCall(call, shareInputs: vmShareInputs)
            }
        }
        // Linux-VM lifecycle bridge: the Linux sibling of `mac_vm_control` above.
        if (run.allowLinuxVMExec || run.allowLinuxVMComputer), macVMManager != nil {
            await server.registerLinuxVMControl(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleLinuxVMControlCall(call, shareInputs: vmShareInputs)
            }
        }
        // Agent-container bridge: exposes `linux_container` so the agent can spin up its own
        // throwaway Linux containers (the lightest rung). Needs a container manager to run them.
        if run.allowAgentContainers, containerManager != nil {
            let sessionImage = run.container?.image ?? ProjectSandbox.defaultImage
            let hostWorktree = run.worktree
            // The scratch mounts are chosen from app records only (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md,
            // section 3.8): the parent session container's spec and the recorded project root (H3-D14).
            let parentSpec = run.container
            let recordedProjectRoot = run.vmShareRoots.first
            await server.registerLinuxContainer(token: token) { [weak self] call in
                guard let self else { return .denied(message: "Session terminated") }
                return await self.handleLinuxContainerCall(
                    call, defaultImage: sessionImage, hostWorktree: hostWorktree,
                    parentSpec: parentSpec, recordedProjectRoot: recordedProjectRoot)
            }
        }
    }

    /// The environment a monitor's command is spawned with: the session container's own, without any
    /// credential variable (companion item E1). The monitor runs as the agent's user and the agent
    /// chooses its command, so `printenv` would otherwise hand it every key the spec holds (the
    /// access token before the proxy rule, a shared control container's provider keys still).
    /// Whatever the login-proxied predicate says; nil spec (a host run) is empty. Pure, for tests.
    static func monitorEnvironment(for container: ContainerSpec?) -> [String: String] {
        NucleicCredentialPort.withoutCredentialVariables(container?.env ?? [:])
    }

    /// Register `nucleic_monitor` when the host wired an event sink.
    func registerMonitor(
        on server: MCPApprovalServer, token: String, run: NucleicPlatformToolRun
    ) async {
        // Monitor bridge: `nucleic_monitor` — arm a background watch whose output re-invokes this
        // session as fresh turns (the working replacement for the blocked provider-native `Monitor`).
        // Present whenever the host wired an event sink. Capture how to spawn the watch in the same
        // environment as the agent's Bash tool (its container when sandboxed, else the host worktree)
        // — `activeContainerName` is already resolved (the container was brought up before this).
        if let sink = run.monitorEventSink {
            monitorEventSink = sink
            monitorSpawnContext = MonitorSpawnContext(
                containerName: run.activeContainerName,
                cspec: run.container,
                workdir: run.container?.workdir ?? run.worktree,
                env: Self.monitorEnvironment(for: run.container),
                uid: run.container?.runAsUID,
                gid: run.container?.runAsGID)
            // The recorded project root of THIS run, for the scratch check of a `container:` start (H3, 3.8).
            let recordedProjectRoot = run.vmShareRoots.first
            await server.registerMonitor(token: token) { [weak self] call in
                guard let self else { return "Session terminated." }
                return await self.handleMonitorCall(call, recordedProjectRoot: recordedProjectRoot)
            }
        }
    }

    /// Stop the processes this instance's tools own. The body of the old
    /// `ClaudeCodeBackend.interruptPlatformToolProcesses`.
    func interruptProcesses() {
        // A leftover `swift test`/build would otherwise outlive the stopped turn and keep holding the
        // shared trunk's build lock. Detached so Stop stays non-blocking; each tree reap self-bounds.
        // `runOnHost`'s own wait observes the kill and returns a real terminated result.
        let handles = Array(inFlightHostHandles.values)
        inFlightHostHandles.removeAll()
        for handle in handles { Task { await handle.terminateTree() } }
        // A container handle's signal implementation targets the guest process group already. Stop
        // it directly (never feed its guest pid to the host descendant walker; pid namespaces can
        // reuse the same number for an unrelated host process).
        let containerHandles = Array(inFlightContainerHandles.values)
        inFlightContainerHandles.removeAll()
        for handle in containerHandles { Task { await handle.terminate() } }
    }

    // MARK: - Monitor bridge (nucleic_monitor)

    /// Arm a `nucleic_monitor` watch: spawn `command` in the same environment as the agent's Bash
    /// tool (the session container, else the host worktree), stream its stdout, and — since the
    /// process is owned by this actor rather than the ephemeral CLI turn — keep it running across
    /// turns. Each batch of output is delivered back to the session as a fresh turn via
    /// ``monitorEventSink``, which is the cross-turn re-invocation the native `Monitor` can't do.
    /// Returns immediately with an armed confirmation; it never blocks the turn.
    private func handleMonitorCall(
        _ call: MCPApprovalServer.MonitorCall, recordedProjectRoot: String?
    ) async -> String {
        guard monitorEventSink != nil, let ctx = monitorSpawnContext else {
            return "Monitoring isn't available in this session."
        }
        // Exactly one source: a shell `command` OR a `ws` WebSocket URL.
        let command = call.command.trimmingCharacters(in: .whitespacesAndNewlines)
        let wsURL = call.wsURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCommand = !command.isEmpty
        let hasWS = !(wsURL?.isEmpty ?? true)
        guard hasCommand != hasWS else {
            return "Pass exactly one source: `command` (a shell command) OR `ws` (a WebSocket URL)."
        }
        guard activeMonitors.count < Self.maxConcurrentMonitors else {
            return "Too many monitors are already running (max \(Self.maxConcurrentMonitors)). "
                + "Let one finish before arming another."
        }
        if hasWS {
            return await armWebSocketMonitor(
                urlString: wsURL!, protocols: call.wsProtocols, description: call.description,
                persistent: call.persistent, timeoutMs: call.timeoutMs)
        }
        let description: String = {
            let d = call.description.trimmingCharacters(in: .whitespacesAndNewlines)
            return d.isEmpty ? Self.hostCommandLabel(command) : d
        }()
        // Where the watch runs: by default the agent's own Bash environment, or — when `container`
        // names one — a throwaway box this session created with `linux_container`, so a watch can see
        // a build's output inside the box that is actually running it.
        var target = MonitorTarget(ctx: ctx)
        var targetedContainer: String? = nil
        if let requested = call.container?.trimmingCharacters(in: .whitespacesAndNewlines),
            !requested.isEmpty
        {
            // Same ownership boundary as `linux_container exec`: only names in this backend session's
            // private map resolve, so `container` can't address the enclosing sandbox, a shared
            // control box, or another session's container.
            guard let spec = agentContainerSpecs[requested] else {
                return "Unknown container '\(requested)'. Create one with linux_container first, or "
                    + "check `list` for the name."
            }
            // The start below restarts a stopped scratch box with its stored mounts, so it is preceded by the
            // check that `linux_container exec` runs before its own start (section 3.8, steps 1 to 6): between
            // a stop and this arm the agent can have replaced the worktree or a root by a link. Not gated on
            // whether the box is running. The worktree is the one the stored spec was created for (`create`
            // stores `hostWorktree` as its `workdir`); the parent's spec and the recorded root are the run's own
            // (`ctx.cspec`, and the recorded root this monitor's registration captured), the values the
            // `linux_container` registration captures. A refusal arms nothing and starts nothing.
            guard let sid = sessionID else { return "No active session for containers." }
            if let message = scratchStartRefusalMessage(
                for: spec, sessionID: sid, hostWorktree: spec.workdir, parentSpec: ctx.cspec,
                recordedProjectRoot: recordedProjectRoot)
            {
                return message
            }
            // A scratch box has no agent shell wiring of its own, so the watch runs with a bare
            // environment in the box's workdir — as `linux_container exec` does.
            target = MonitorTarget(
                containerName: requested, cspec: spec, workdir: spec.workdir, env: [:],
                uid: nil, gid: nil)
            targetedContainer = requested
        }
        // Hold an activity ref on the container the watch runs in so it doesn't idle-stop after the
        // arming turn ends and kill the watch's exec'd process — and, for a scratch box, the work the
        // watch was armed to observe. Balanced once when the monitor stops. Host runs need no pin (the
        // process is a direct child of this app).
        var pinnedContainerName: String? = nil
        if let cspec = target.cspec, let cm = containerManager,
            let result = try? await cm.ensureRunning(cspec)
        {
            pinnedContainerName = result.name
        }
        let handle: any ProcessHandle
        do {
            handle = try await spawnMonitorProcess(command: command, target: target)
        } catch {
            if let name = pinnedContainerName { await containerManager?.finished(name: name) }
            return "Couldn't start the monitor: \(error)"
        }
        monitorSeq += 1
        let id = "mon-\(monitorSeq)"
        let run = MonitorRun(
            source: .process(handle), isWebSocket: false, description: description,
            pinnedContainerName: pinnedContainerName)
        run.task = Task { [weak self] in await self?.pumpMonitor(id: id, handle: handle) }
        activeMonitors[id] = run
        armMonitorDeadline(id: id, persistent: call.persistent, timeoutMs: call.timeoutMs)
        let bound = call.persistent
            ? "It runs until the command exits or the session ends"
            : "It runs until the command exits, the session ends, or — at the earliest once past the "
                + "timeout — the command goes idle with near-zero CPU and disk I/O (a command that is "
                + "still working past the timeout keeps running)"
        let whereRun = targetedContainer.map { " in container \($0)" } ?? ""
        return "Monitor armed (\(id)): watching \"\(description)\"\(whereRun). Each batch of output "
            + "arrives as a new turn in this chat — you don't need to wait, just end your turn and "
            + "you'll be re-invoked when it fires. \(bound)."
    }

    /// Arm a WebSocket-source monitor: open the socket and stream each inbound text frame as an
    /// event (binary frames become a placeholder line), delivered through the same coalesce/cap
    /// path as a command monitor. Darwin-only — see ``MonitorSource``; the Linux runner gets a
    /// clear fallback to a `command` source.
    private func armWebSocketMonitor(
        urlString: String, protocols: [String], description rawDescription: String,
        persistent: Bool, timeoutMs: Int?
    ) async -> String {
        #if canImport(Darwin)
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
            scheme == "ws" || scheme == "wss"
        else {
            return "Invalid WebSocket URL — pass a ws:// or wss:// URL in `ws.url`."
        }
        let description: String = {
            let d = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            return d.isEmpty ? (url.host ?? "websocket") : d
        }()
        let task = protocols.isEmpty
            ? URLSession.shared.webSocketTask(with: url)
            : URLSession.shared.webSocketTask(with: url, protocols: protocols)
        task.resume()
        monitorSeq += 1
        let id = "mon-\(monitorSeq)"
        let run = MonitorRun(
            source: .webSocket(task), isWebSocket: true, description: description,
            pinnedContainerName: nil)
        run.task = Task { [weak self] in await self?.pumpMonitorWebSocket(id: id) }
        activeMonitors[id] = run
        armMonitorDeadline(id: id, persistent: persistent, timeoutMs: timeoutMs)
        let bound = persistent
            ? "It runs until the socket closes or the session ends"
            : "It runs until the socket closes, the session ends, or — at the earliest once past the "
                + "timeout — the socket goes quiet for that same window (a socket still pushing frames "
                + "past the timeout keeps running)"
        return "Monitor armed (\(id)): watching WebSocket \"\(description)\". Each text frame arrives "
            + "as a new turn in this chat — you don't need to wait, just end your turn and you'll be "
            + "re-invoked when it fires. \(bound)."
        #else
        return "WebSocket monitors aren't supported on this host. Use a `command` source instead "
            + "(e.g. `websocat \(urlString)` if available, or a poll loop)."
        #endif
    }

    /// Balance a monitor's container activity ref exactly once, re-arming that container's idle timer.
    private func releaseMonitorContainer(_ run: MonitorRun) async {
        guard let name = run.pinnedContainerName, !run.containerReleased else { return }
        run.containerReleased = true
        await containerManager?.finished(name: name)
    }

    /// Spawn a monitor command as a login-shell child, in the target container (over the same vsock
    /// exec path the agent uses) or on the host worktree. The returned handle streams stdout the pump
    /// consumes; the process is a child of this app (not the ephemeral CLI), so it survives the turn.
    private func spawnMonitorProcess(command: String, target: MonitorTarget) async throws
        -> any ProcessHandle
    {
        if let name = target.containerName, let containerManager {
            return try await containerManager.exec(
                name: name, workdir: target.workdir, env: target.env,
                argv: CommandInterceptor.agentShellArgv(command), uid: target.uid, gid: target.gid)
        }
        // The host twin of the container branch's `agentShellArgv` (docs/HYDRASHELL.md §7.7.1): same
        // helper as `runOnHost`, so the two monitor arms stay symmetric. Observation env rides
        // along only when hydrashell is actually picked (zsh would ignore it).
        let argv = CommandInterceptor.hostShellArgv(command)
        var env = target.env
        if argv[0] != "/bin/zsh", let sid = sessionID {
            if let endpoint = hostControlEndpoint {
                env.merge(
                    CommandInterceptor.hookEnv(
                        host: endpoint.host, port: endpoint.port, token: endpoint.token,
                        sessionID: sid, commandTracing: false,
                        shellCapture: HostShellSettings.shellCapture, environment: .host)
                ) { _, new in new }
            } else if let socket = hostShellSocketPath, let token = serverToken {
                env["NUCLEIC_SHELL_SOCKET"] = socket
                env["NUCLEIC_HOOK_TOKEN"] = token
                env["NUCLEIC_SESSION_ID"] = sid.rawValue
                env["NUCLEIC_SHELL_CAPTURE"] = HostShellSettings.shellCapture
                env["NUCLEIC_SHELL_ENVIRONMENT_KIND"] = HydrashellEnvironment.host.kind.rawValue
                env["NUCLEIC_SHELL_ENVIRONMENT_ID"] = HydrashellEnvironment.host.id
                env["NUCLEIC_SHELL_ENVIRONMENT_LABEL"] = HydrashellEnvironment.host.label
            }
        }
        let spec = ProcessSpec(
            executable: argv[0],
            args: Array(argv.dropFirst()),
            cwd: target.workdir,
            env: env,
            stdinMode: .closed,
            removeFromEnvironment: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "CODEX_API_KEY"])
        return try await processHost.launch(spec)
    }

    /// Arm a bounded monitor's age timer. The age NEVER stops the watch by itself — when it lapses,
    /// ``beginMonitorStallWatch(id:ageNanos:)`` starts looking for evidence the source is actually
    /// wedged, and only that evidence reaps it. A persistent monitor arms nothing.
    ///
    /// The timer is owned by the ``MonitorRun`` (not the pump) so every end path cancels it through the
    /// same claim, and a cancelled timer can never race a natural exit into a second closing note.
    private func armMonitorDeadline(id: String, persistent: Bool, timeoutMs: Int?) {
        guard !persistent, let run = activeMonitors[id] else { return }
        let ageNanos = UInt64(min(max(timeoutMs ?? 300_000, 1_000), 3_600_000)) * 1_000_000
        run.deadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ageNanos)
            // `try?` swallows the cancellation error, so a cancelled timer would otherwise fall
            // straight through and stop a monitor that already ended on its own.
            if Task.isCancelled { return }
            await self?.beginMonitorStallWatch(id: id, ageNanos: ageNanos)
        }
    }

    /// A bounded monitor is now past its age. Decide whether it is wedged or merely slow, and reap it
    /// only in the first case — "past an age" alone is not evidence of a hang.
    ///
    /// For a process source this hands the verdict to ``ProcessStallMonitor``, which requires the tree
    /// to be output-silent AND under both the CPU and disk-I/O thresholds continuously before it fires;
    /// a single busy sample resets that window, so a slow build keeps running. When the pid is
    /// host-samplable the confirmation window is ``monitorStallIdleNanos``; when it isn't (container /
    /// VM handles, whose guest pid can't be sampled from here) output-idle is the only signal, so the
    /// bar is the full age window of complete silence instead of a short one.
    ///
    /// A WebSocket source has no process to sample: its liveness is frame arrival, so it re-checks idle
    /// time against the same window.
    private func beginMonitorStallWatch(id: String, ageNanos: UInt64) {
        guard let run = activeMonitors[id], !run.stopped else { return }
        switch run.source {
        case .process(let handle):
            let samplable = handle.supportsHostCPUSampling
            let cpuSampler: (@Sendable () -> UInt64)?
            let ioSampler: (@Sendable () -> UInt64)?
            if samplable {
                let pid = handle.processID
                cpuSampler = { hostProcessTreeCPUNanos(of: pid) }
                ioSampler = { hostProcessTreeIOBytes(of: pid) }
            } else {
                cpuSampler = nil
                ioSampler = nil
            }
            let monitor = ProcessStallMonitor(
                handle: handle,
                config: ProcessStallConfig(
                    idleThresholdNanos: samplable ? Self.monitorStallIdleNanos : ageNanos),
                cpuSampler: cpuSampler,
                ioSampler: ioSampler,
                onStall: { [weak self] _ in await self?.stopMonitor(id: id, reason: .stalled) },
                // Recovery needs no action: the monitor re-arms itself and fires again if the
                // command goes quiet for good.
                onResolve: { _ in })
            run.stallMonitor = monitor
            monitor.start()
        #if canImport(Darwin)
        case .webSocket:
            run.deadlineTask = Task { [weak self] in
                await self?.watchWebSocketIdle(id: id, windowNanos: ageNanos)
            }
        #endif
        }
    }

    #if canImport(Darwin)
    /// Reap a past-its-age WebSocket monitor once — and only once — the socket has been silent for a
    /// full window. A feed still pushing frames is live work and is left alone; each frame pushes the
    /// decision out by another window.
    private func watchWebSocketIdle(id: String, windowNanos: UInt64) async {
        while true {
            guard let run = activeMonitors[id], !run.stopped else { return }
            let idle = DispatchTime.now().uptimeNanoseconds &- run.lastEventNanos
            if idle >= windowNanos {
                await stopMonitor(id: id, reason: .stalled)
                return
            }
            try? await Task.sleep(nanoseconds: windowNanos &- idle)
            if Task.isCancelled { return }
        }
    }
    #endif

    /// Consume a monitor's stdout until the command exits, coalescing lines into batched deliveries.
    /// Emits a closing note when the watch ends so the agent isn't left expecting more events from a
    /// monitor that's already done. The bounded-watch deadline is owned by the run, not this pump.
    private func pumpMonitor(id: String, handle: any ProcessHandle) async {
        do {
            for try await line in handle.stdoutLines {
                // Over the event cap → the monitor already stopped itself; stop pumping.
                let keepGoing = await appendMonitorLine(
                    id: id, text: String(decoding: line, as: UTF8.self))
                if !keepGoing { return }
            }
        } catch {
            // Stream ended abnormally (process died / container torn down) — fall through to finish.
        }
        await finishMonitor(id: id, reason: .exited)
    }

    #if canImport(Darwin)
    /// Consume a monitor's WebSocket frames until the socket closes (or the bounded timeout fires),
    /// delivering each text frame through the same coalesce/cap path as stdout lines. Binary frames
    /// become a placeholder line. The task is read from the monitor's state (never captured across
    /// the concurrency boundary — `URLSessionWebSocketTask` isn't `Sendable`).
    private func pumpMonitorWebSocket(id: String) async {
        guard let run = activeMonitors[id], case .webSocket(let task) = run.source else { return }
        while true {
            do {
                let message = try await task.receive()
                let text: String
                switch message {
                case .string(let string): text = string
                case .data(let data): text = "[binary frame, \(data.count) bytes]"
                @unknown default: text = "[unknown frame]"
                }
                let keepGoing = await appendMonitorLine(id: id, text: text)
                if !keepGoing { return }
            } catch {
                break  // socket closed or errored — end the watch
            }
        }
        await finishMonitor(id: id, reason: .exited)
    }
    #endif

    /// Kill a monitor's underlying source — tree-kill a process, or cancel a WebSocket.
    private func terminateMonitorSource(_ run: MonitorRun) async {
        switch run.source {
        case .process(let handle): await handle.terminateTree()
        #if canImport(Darwin)
        case .webSocket(let task): task.cancel(with: .goingAway, reason: nil)
        #endif
        }
    }

    /// Append one stdout line to a monitor's pending batch and schedule a coalesced flush. Enforces
    /// the per-monitor event cap (auto-stops an over-chatty watch, like the native tool). Returns
    /// `false` once the monitor has stopped, so the pump loop ends.
    private func appendMonitorLine(id: String, text: String) async -> Bool {
        guard let run = activeMonitors[id], !run.stopped else { return false }
        run.delivered += 1
        run.lastEventNanos = DispatchTime.now().uptimeNanoseconds
        if run.delivered > Self.maxMonitorEvents {
            guard let run = claimMonitor(id: id) else { return false }
            await terminateMonitorSource(run)
            await releaseMonitorContainer(run)
            await deliverMonitorNotice(
                "[monitor \(id) (\(run.description)) stopped: it produced more than "
                    + "\(Self.maxMonitorEvents) events. If you still need this signal, re-arm "
                    + "nucleic_monitor with a tighter filter so it emits only the lines you'd act on.]",
                label: run.description)
            return false
        }
        run.pending.append(text)
        if !run.flushScheduled {
            run.flushScheduled = true
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: Self.monitorCoalesceNanos)
                await self?.flushMonitor(id: id)
            }
        }
        return true
    }

    /// Deliver a monitor's accumulated lines as one turn, resetting the coalesce window.
    private func flushMonitor(id: String) async {
        guard let run = activeMonitors[id], !run.stopped else { return }
        run.flushScheduled = false
        let lines = run.pending
        run.pending.removeAll()
        guard !lines.isEmpty else { return }
        await deliverMonitorTurn(label: run.description, lines: lines)
    }

    /// Send one monitor wake-up: the agent is re-invoked with `lines`, preceded by any administrative
    /// notices that were parked waiting for a ride (see ``deliverMonitorNotice(_:label:)``). Every
    /// monitor delivery goes through here, so a parked notice always leaves on the next real event
    /// instead of buying a turn of its own.
    ///
    /// The sink runs in its own task so the wake-up never inherits the caller's cancellation. The
    /// end paths deliver from the very task that ``claimMonitor(id:)`` just cancelled — the pump on a
    /// natural exit or over-cap stop, the stall watch or WebSocket idle timer on a reap — and a turn
    /// started from a cancelled task used to lose its MCP servers ("MCP configuration could not be
    /// resolved: CancellationError()").
    private func deliverMonitorTurn(label: String, lines: [String]) async {
        guard let sink = monitorEventSink else { return }
        let parked = takePendingMonitorNotices()
        let all = parked + lines
        guard !all.isEmpty else { return }
        let text = all.joined(separator: "\n")
        await Task { await sink(label, text) }.value
    }

    /// Whether an administrative monitor notice can be parked to ride out with a later event, instead
    /// of waking the agent by itself.
    ///
    /// Every monitor delivery re-invokes the agent as a whole turn, so a notice sent on its own buys a
    /// full turn to say "nothing happened" — the "just the old monitor's teardown notices, nothing to
    /// act on" turn, at the cost of a real inference pass. Parking is safe exactly while something else
    /// is going to wake the agent anyway: another armed watch. With trailing output in hand the wake is
    /// already happening, so the notice rides along with it and nothing needs parking. When neither
    /// holds, the notice IS the signal the agent is parked waiting for and must go now.
    static func monitorNoticeCanBeParked(hasTrailingOutput: Bool, otherMonitorsArmed: Bool) -> Bool {
        !hasTrailingOutput && otherMonitorsArmed
    }

    /// Deliver an administrative notice — a watch ended, or was stopped for being over-chatty — with
    /// any trailing output it should be carried out with. These notices carry no work of their own:
    /// they exist so the agent doesn't sit waiting on a watch that is already dead, so they are parked
    /// rather than spent on a turn whenever ``monitorNoticeCanBeParked(hasTrailingOutput:otherMonitorsArmed:)``
    /// allows. ``monitorNoticeParkNanos`` bounds how long a parked notice waits for a ride.
    private func deliverMonitorNotice(_ note: String, label: String, trailing: [String] = []) async {
        guard monitorEventSink != nil else { return }
        guard
            !Self.monitorNoticeCanBeParked(
                hasTrailingOutput: !trailing.isEmpty, otherMonitorsArmed: !activeMonitors.isEmpty)
        else { return parkMonitorNotice(note, label: label) }
        await deliverMonitorTurn(label: label, lines: trailing + [note])
    }

    /// Park a notice until a real event carries it, or the backstop timer gives up waiting for one.
    private func parkMonitorNotice(_ note: String, label: String) {
        pendingMonitorNotices.append(note)
        pendingMonitorNoticeLabel = label
        guard pendingNoticeTask == nil else { return }
        pendingNoticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.monitorNoticeParkNanos)
            if Task.isCancelled { return }
            await self?.flushPendingMonitorNotices()
        }
    }

    /// Take the parked notices, atomically, and disarm the backstop — the caller now owns delivering
    /// them. No suspension between the read and the clear, so two concurrent deliveries can't both
    /// carry the same notice.
    private func takePendingMonitorNotices() -> [String] {
        pendingNoticeTask?.cancel()
        pendingNoticeTask = nil
        let notices = pendingMonitorNotices
        pendingMonitorNotices.removeAll()
        return notices
    }

    /// No real event came along to carry the parked notices, so spend the turn on them now rather than
    /// leave the agent waiting indefinitely on a watch that already ended.
    private func flushPendingMonitorNotices() async {
        pendingNoticeTask = nil
        let label = pendingMonitorNoticeLabel ?? "monitor"
        await deliverMonitorTurn(label: label, lines: [])
    }

    /// Reason a monitor ended, for the closing note wording.
    private enum MonitorEndReason: Equatable {
        /// The source ended on its own — the command exited, or the WebSocket closed.
        case exited
        /// Past its age AND confirmed quiet: reaped as wedged (see ``beginMonitorStallWatch(id:ageNanos:)``).
        case stalled
        case shutdown
    }

    /// Claim a monitor for ending, atomically. Returns the run to exactly ONE caller — the first to
    /// claim it — and nil to every other; the winner owns the teardown and the single closing note.
    ///
    /// This is the whole fix for the double-end race: it removes the run from ``activeMonitors``, marks
    /// it stopped, and cancels its timers with NO suspension point in between, so a deadline firing
    /// concurrently with a natural exit can no longer slip through a half-finished teardown and deliver
    /// a second, contradictory note ("reached its timeout" on a command that had already exited).
    private func claimMonitor(id: String) -> MonitorRun? {
        guard let run = activeMonitors[id], !run.stopped else { return nil }
        activeMonitors[id] = nil
        run.stopped = true
        run.task?.cancel()
        run.deadlineTask?.cancel()
        run.stallMonitor?.cancel()
        return run
    }

    /// Stop an armed monitor early (confirmed stall, or teardown). Kills the process tree, cancels the
    /// pump, balances the container ref, and — except on session shutdown — delivers a closing note.
    private func stopMonitor(id: String, reason: MonitorEndReason) async {
        guard let run = claimMonitor(id: id) else { return }
        await terminateMonitorSource(run)
        await releaseMonitorContainer(run)
        if reason != .shutdown { await deliverMonitorEnd(run: run, id: id, reason: reason) }
    }

    /// The pump saw the command exit on its own: claim the monitor, flush any tail, balance the
    /// container ref, and note the end. Claiming BEFORE the flush is what keeps the flush's suspension
    /// from being a window in which the deadline can end the same monitor a second time.
    private func finishMonitor(id: String, reason: MonitorEndReason) async {
        guard let run = claimMonitor(id: id) else { return }
        // Carry the final partial batch out WITH the closing note, in one turn — sending the tail and
        // then "…and it ended" as two wake-ups costs two full turns to say one thing.
        let lines = run.pending
        run.pending.removeAll()
        await releaseMonitorContainer(run)
        await deliverMonitorEnd(run: run, id: id, reason: reason, trailing: lines)
    }

    /// Tell the session a monitor stopped, so the agent doesn't keep waiting on a dead watch. Called
    /// exactly once per monitor, by whichever end path claimed it. `trailing` is the watch's last
    /// unflushed output, which rides out in the same turn as the note.
    private func deliverMonitorEnd(
        run: MonitorRun, id: String, reason: MonitorEndReason, trailing: [String] = []
    ) async {
        guard monitorEventSink != nil else { return }
        let why: String
        if reason == .stalled {
            why = run.isWebSocket
                ? "it passed its timeout and the socket then went silent for that same window"
                : "it passed its timeout and the command then went idle — no output and near-zero "
                    + "CPU and disk I/O — so it was treated as wedged and its process tree was killed"
        } else if run.isWebSocket {
            why = "the WebSocket closed"
        } else {
            why = "the watched command exited"
        }
        // Name the watch inline: a parked notice can be carried out by a DIFFERENT monitor's delivery,
        // whose label heads the turn, so the note has to identify itself.
        let note = "[monitor \(id) (\(run.description)) ended: \(why).]"
        await deliverMonitorNotice(note, label: run.description, trailing: trailing)
    }

    /// Kill every armed monitor (session ``shutdown()``). Silent — the session is going away, so a
    /// closing note would have nowhere to land. Still balances each container ref.
    func teardownMonitors() async {
        // Parked notices die with the session too — there is no turn left to carry them.
        pendingNoticeTask?.cancel()
        pendingNoticeTask = nil
        pendingMonitorNotices.removeAll()
        for id in Array(activeMonitors.keys) {  // snapshot: each claim mutates `activeMonitors`
            guard let run = claimMonitor(id: id) else { continue }
            await terminateMonitorSource(run)
            await releaseMonitorContainer(run)
        }
    }

    /// Kill every armed monitor because the *user* said so — the composer's Stop button on a chat
    /// parked "Monitoring…" (``AgentBackend/stopArmedMonitors()``). Same teardown as
    /// ``teardownMonitors()``, and silent for the same reason: the session isn't going away, but the
    /// person ending the wait is looking right at the chat, so re-invoking the agent to tell it the
    /// watches are gone would spend a whole turn on something the next thing they type will say
    /// anyway. Parked administrative notices go with them — they were only waiting for another watch
    /// to carry them out, and with none left they'd sit until the backstop fires and buy a turn to
    /// report a wait that is already over. Returns each stopped watch's description so the host can
    /// name them in the transcript.
    func stopArmedMonitors() async -> [String] {
        pendingNoticeTask?.cancel()
        pendingNoticeTask = nil
        pendingMonitorNotices.removeAll()
        var stopped: [String] = []
        for id in Array(activeMonitors.keys) {  // snapshot: each claim mutates `activeMonitors`
            guard let run = claimMonitor(id: id) else { continue }
            await terminateMonitorSource(run)
            await releaseMonitorContainer(run)
            stopped.append(run.description)
        }
        return stopped
    }

    /// Review and import one host file into the agent worktree, in three steps. First
    /// `ArtifactCopier.prepare` opens the source once and walks the worktree and the existing
    /// destination folders link-free; a refusal goes to the agent with NO card. Then the card, which
    /// shows the real source and the real destination that were just opened. Last
    /// `ArtifactCopier.commit` writes through what `prepare` held. Remembered grants are never
    /// consulted: an unrestricted source path is host access even though the write side is
    /// confined, so outside Auto the user sees the exact source and destination every time. An Auto
    /// chat copies without asking unless its run is sandboxed and host execution is off
    /// (`CopyArtifactGate.needsCard`): then the card shows in Auto too, because the copy is the only
    /// way left for that agent to read a host file.
    private func handleCopyArtifactCall(
        _ call: MCPApprovalServer.CopyArtifactCall, worktree: String, runsInSandbox: Bool,
        hostExecAllowed: Bool
    ) async -> MCPApprovalServer.CopyArtifactReply {
        let relativeDestination: String
        do {
            relativeDestination = try ArtifactCopier.relativeDestination(call.destination)
        } catch {
            return .failed(message: error.localizedDescription)
        }
        guard NSString(string: call.source).isAbsolutePath else {
            return .failed(message: ArtifactCopier.CopyError.sourceMustBeAbsolute.localizedDescription)
        }

        let prepared: ArtifactCopier.Prepared
        do {
            prepared = try ArtifactCopier.prepare(
                source: call.source, destination: relativeDestination, worktree: worktree)
        } catch {
            return .failed(message: error.localizedDescription)
        }

        if CopyArtifactGate.needsCard(
            autoApprove: autoApprove, runsInSandbox: runsInSandbox, hostExecAllowed: hostExecAllowed)
        {
            if let denial = await approveCopyArtifact(prepared) {
                return denial
            }
        }

        if let conflictCoordinator {
            let outcome = await conflictCoordinator.arbitrate(
                sessionID: sessionID ?? SessionID(rawValue: "unknown"), task: "",
                files: [relativeDestination], toolUseID: nil)
            switch outcome.resolution {
            case .deferred, .cancelled:
                return .denied(message: outcome.denialNotice
                    ?? "This copy was not made: its destination overlaps work another active "
                        + "Nucleic agent has in progress, and the user declined it. Leave that path "
                        + "as it is and carry on with the rest of your task.")
            case .proceed, .noConflict:
                if let notice = outcome.refreshNotice { return .denied(message: notice) }
            }
        }

        do {
            let result = try ArtifactCopier.commit(prepared)
            return .copied(
                source: result.source, destination: result.destination,
                byteCount: result.byteCount)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }

    /// Surface the `copy_artifact` card and wait for it: nil when the user allows the copy, else the
    /// reply to send back. The card names the file that was OPENED (its real path) and the folder
    /// that was walked (the real destination), not the agent's spelling of either.
    private func approveCopyArtifact(
        _ prepared: ArtifactCopier.Prepared
    ) async -> MCPApprovalServer.CopyArtifactReply? {
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: MCPApprovalServer.qualifiedCopyArtifactToolName,
            input: .object([
                "source": .string(prepared.realSource),
                "destination": .string(prepared.realDestination),
            ]),
            title: HostWriteTexts.copyArtifactCardTitle(
                name: (prepared.relative as NSString).lastPathComponent),
            // Reading an arbitrary host path crosses the same trust boundary as host_exec, even
            // though this tool cannot execute and its destination is confined to the worktree.
            risk: .hostExec,
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .deny(let reason):
            return .denied(message: reason ?? "The user declined to copy this artifact.")
        case .cancelRun:
            interruptRequested = true
            await cancelRun()
            return .denied(message: "The user cancelled the run.")
        case .allow, .allowAlways:
            // Older clients may still offer a remembered grant. Treat it as approval for this call
            // only; current Mac/iOS surfaces suppress that option for `copy_artifact`.
            return nil
        }
    }

    /// The code `command` would run that is the agent's own (empty when it runs only established
    /// programs). The classifier reads the text; the provenance check reads the files.
    private func agentCodeJudgements(
        for command: String, workdir: String, scope: HostExecRunScope
    ) async -> [HostExecAgentCodeJudgement] {
        let findings = HostExecAgentCode.findings(in: command)
        guard !findings.isEmpty else { return [] }
        let context = HostExecProvenanceContext(
            workdir: workdir, worktreeRoot: scope.worktree, watchStart: hostExecWatchStart)
        return await configuration.agentCodeProvenance.agentCode(in: findings, context: context)
    }

    /// Gate + run a `host_exec` call. This path never consults the always-rule cache. In an Auto
    /// chat it runs unprompted. Otherwise it surfaces an explicit approval every time, unless the
    /// user previously chose "Allow for this session" (which only an explicit choice can set).
    /// Internal (not private) so the gate tests can drive it without a server.
    func handleHostExecCall(
        _ call: MCPApprovalServer.HostExecCall, workdir: String, scope: HostExecRunScope
    ) async -> MCPApprovalServer.HostExecReply {
        // Programmatic resistance (HostExecPolicy): host_exec escapes the sandbox onto the shared
        // macOS host, so it is a last resort for the macOS-only toolchain — not a general shell.
        // Sort the command before doing anything else.
        var decision = HostExecPolicy.classify(call.command)

        // Reading a `.env` secrets file is forbidden outright — denied here, before anything else,
        // and no session grant can ever wave it through.
        if case .secretFileBlocked = decision {
            return .denied(message: HostExecPolicy.secretFileBlockedDenial())
        }

        // Code the agent wrote does not run on the user's real Mac, in any language or form. This
        // comes before every name-based rule, because a trusted program name (`swift`, `xcrun`,
        // `find`) is exactly what such code hides behind: `swift probe.swift` is not a build.
        let agentCode = await agentCodeJudgements(for: call.command, workdir: workdir, scope: scope)
        if !agentCode.isEmpty {
            let hostState = call.hostState?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard HostExecPolicy.isAcceptableReason(hostState) else {
                return .denied(message: HostExecPolicy.agentCodeDenial(
                    agentCode, sandboxes: scope.sandboxes, hostStateWasVague: !hostState.isEmpty))
            }
            decision = .agentCode
        }

        // A command that plainly runs in the container is refused right here, with a pointer back
        // to the container — it never reaches an approval prompt.
        if case .containerRunnable(let program) = decision {
            return .denied(message: HostExecPolicy.containerRunnableDenial(program: program))
        }

        // Every accepted call must justify why the container can't do it. Empty/vague is refused
        // (the agent retries with a real reason), keeping the escape hatch deliberate.
        guard HostExecPolicy.isAcceptableReason(call.reason) else {
            return .denied(message: HostExecPolicy.missingReasonMessage())
        }

        // "Allow for this session" only ever blankets genuine host-only builds. An ambiguous
        // command (make, bash -c "…", a bare script path) can't be shown to need the host, and a
        // read-only inspection command — where a `-exec`/`-o`/`!cmd` escape could hide inside an
        // otherwise-benign tool — is shown in full each time too; both ALWAYS re-prompt, so a prior
        // session grant can never wave either through unseen. Agent code always gets its own card.
        let forceFreshPrompt: Bool
        switch decision {
        case .ambiguous, .readOnly, .agentCode:
            forceFreshPrompt = true
        case .hostOnly, .containerRunnable, .secretFileBlocked:
            forceFreshPrompt = false
        }

        // Auto allows everything, host_exec included. It outranks `forceFreshPrompt`, which exists
        // to stop a *session grant* from covering commands the user never saw, not to override a
        // standing decision. The hard denials above are unaffected: they returned before this point,
        // and agent code is never auto-approved.
        let autoApproved = HostExecPolicy.autoApproves(decision, chatIsAuto: autoApprove)

        if !autoApproved, forceFreshPrompt || !hostExecSessionGranted {
            var input: [String: JSONValue] = [
                "command": .string(call.command),
                "reason": .string(call.reason),
                // The host cwd this command runs in, so the approval card can resolve `$PWD`.
                "cwd": .string(workdir),
            ]
            if decision == .agentCode {
                // Shown on the card; their presence also makes the card one that can never become
                // a remembered allow (`ApprovalCoordinator.forbidsRememberedAllow`).
                input[HostExecPolicy.agentCodeInputKey] = .array(agentCode.map { .string($0.display) })
                input[HostExecPolicy.hostStateInputKey] = .string(call.hostState ?? "")
            }
            let request = ApprovalRequest(
                id: .generate(),
                sessionID: sessionID ?? SessionID(rawValue: "unknown"),
                toolCallID: nil,
                toolName: MCPApprovalServer.qualifiedHostExecToolName,
                input: .object(input),
                title: decision == .agentCode
                    ? "Run code the agent wrote on host: \(Self.oneLine(call.command))"
                    : "Run on host: \(Self.oneLine(call.command))",
                risk: .hostExec,
                createdAt: configuration.now())

            // Nobody watches an unattended chat, so its agent-code card is denied after a while
            // instead of holding the run forever.
            var timeout: Task<Void, Never>?
            if decision == .agentCode, scope.unattended {
                let approvals = approvals
                let wait = configuration.unattendedAgentCodeTimeout
                timeout = Task {
                    try? await Task.sleep(for: wait)
                    // The card may not be registered yet when the wait is very short; keep trying
                    // until it is answered one way or the other.
                    while !Task.isCancelled {
                        let outcome = await approvals.resolve(
                            request.id, .deny(reason: nil), by: HostExecPolicy.agentCodeTimeoutResponder)
                        if outcome != .unknownID { return }
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
            }
            emit(.approvalRequested(request), nativeType: "mcp/tools/call")
            let resolved = await approvals.waitForDecision(request)
            timeout?.cancel()
            emit(.approvalResolved(resolved), nativeType: nil)

            switch resolved.decision {
            case .deny(let reason):
                if decision == .agentCode {
                    let timedOut = resolved.decidedBy == HostExecPolicy.agentCodeTimeoutResponder
                    return .denied(message: HostExecPolicy.agentCodeNotApproved(
                        sandboxes: scope.sandboxes,
                        timedOutAfter: timedOut ? configuration.unattendedAgentCodeTimeout : nil,
                        userReason: timedOut ? nil : reason))
                }
                return .denied(message: HostExecPolicy.userDeniedMessage(reason))
            case .cancelRun:
                interruptRequested = true
                await cancelRun()
                return .denied(message: "The user cancelled the run.")
            case .allowAlways:
                // "Allow for this session" — but only a host-only build earns the blanket; an
                // ambiguous command stays gated per-call (see forceFreshPrompt above).
                if !forceFreshPrompt { hostExecSessionGranted = true }
            case .allow:
                break
            }
        }

        // Host-command concurrency gate (HOST_EXEC §concurrency): before running on the shared host,
        // claim a run slot so two sessions don't fire *similar* commands (e.g. two builds) at once —
        // which thrash the host toolchain, and for nvrsion sessions sharing one trunk collide on the
        // same build directory. On a detected conflict the user gets an in-chat prompt naming the
        // other session with three choices: "Run anyway" overrides a false positive, "Wait" queues
        // behind the running twin and auto-runs once it's clear, "Cancel" skips. The slot is held
        // only for the command's duration. Fail-open: with no coordinator (host-only/test setups),
        // just run, exactly as before.
        guard let coordinator = conflictCoordinator, let sid = sessionID else {
            return await runOnHost(command: call.command, workdir: workdir, shell: call.shell)
        }
        var override = false
        while true {
            switch await coordinator.beginHostCommand(
                sessionID: sid, command: call.command, override: override)
            {
            case .clear:
                let reply = await runOnHost(
                    command: call.command, workdir: workdir, shell: call.shell)
                await coordinator.endHostCommand(sessionID: sid)
                return reply
            case .conflict(let conflicts):
                // An auto-approved call has nobody watching to answer the three-way conflict card, so
                // asking would park the run indefinitely on a question about *scheduling*, not about
                // whether the command may run. Take the conservative answer the card offers — wait —
                // which keeps the host-thrash protection and still lands the command once the twin
                // finishes. Stop still breaks the wait.
                let resolution =
                    autoApproved
                    ? HostConflictResolution.wait
                    : await surfaceHostCommandConflict(command: call.command, conflicts: conflicts)
                switch resolution {
                case .runAnyway:
                    override = true  // user dismissed it as a false positive — re-claim, forcing past it
                    continue
                case .wait:
                    // FIFO wait: queue behind the running twin(s), poll until it's our turn, then run.
                    // A nil reply means the run was interrupted (Stop) before the slot freed.
                    if let reply = await waitForHostCommandSlot(
                        sessionID: sid, command: call.command, workdir: workdir,
                        shell: call.shell, conflicts: conflicts, coordinator: coordinator)
                    {
                        return reply
                    }
                    return .denied(message: "The run was cancelled while waiting for the host to free up.")
                case .skip:
                    return .denied(message: Self.hostConflictDenial(conflicts))
                }
            }
        }
    }

    /// Drop the one-time "VM opened" transcript note when a guest becomes usable *anew* for this
    /// session, so the chat gets a clickable "Open VM Monitor" affordance (the flagged note the
    /// transcript renders with a button). Fires on a cold open — it wasn't live (a fresh clone, or a
    /// reboot from a stopped / idle-stopped clone) — and on a thaw from suspension — it was live but
    /// paused, which `ensureRunning` (or an explicit `mac_vm_control resume`) transparently resumes.
    /// Both flags are the VM's state *before* the boot, since a suspended VM still reads as running
    /// (it stays in the live registry, just paused) and would otherwise slip past. A plain reuse of an
    /// already-running, unpaused VM adds nothing. `label` names the guest OS in the copy.
    /// Returns the "state could not be restored" notice when this boot was a failed-restore cold start,
    /// so a caller building a tool reply can repeat it there (the transcript note this emits is for the
    /// human; the agent needs it in the reply it actually reads). `nil` on a healthy boot/resume.
    /// `finishing` is the "Booting…" / "Resuming…" activity line this open completes: the opened note
    /// becomes that line's outcome (rewriting it in place) rather than a second row.
    @discardableResult
    private func announceVMOpened(
        wasRunning: Bool, wasPaused: Bool, label: String,
        manager: MacVMManager? = nil, name: String? = nil, finishing line: ActivityLine? = nil
    ) async -> String? {
        // A resume whose saved state VZ refused cold-boots the guest instead (see
        // `MacVMEngine.performBoot`). Every boot/reuse path funnels through here, so this is the one
        // place that catches it for exec, computer-use, AND the explicit control op — and it must be
        // read even when the note below is skipped, so the loss can't be swallowed by an early return.
        var lost: String?
        if let manager, let name { lost = await manager.takeRestoreFailure(name: name) }
        if let lost {
            emit(
                .note(NoteEvent(
                    text: "The \(label) VM cold-booted. \(lost)", icon: "exclamationmark.triangle")),
                nativeType: nil)
        }
        // "Resumed" would be a lie when the restore failed — the guest came back empty.
        let verb = lost != nil ? "Rebooted" : (wasPaused ? "Resumed" : "Opened")
        guard !wasRunning || wasPaused else {
            finishActivity(line, "\(verb) the \(label) VM.")
            return lost
        }
        emit(
            .note(NoteEvent(
                text: "\(verb) the \(label) VM. Open the VM Monitor to watch its screen.",
                icon: "display",
                vmMonitor: true,
                activity: line.map { NoteActivity(id: $0.id, phase: .finished) })),
            nativeType: nil)
        return lost
    }

    /// A transcript activity line in flight — the handle `beginActivity` returns so the work's outcome
    /// can rewrite the line to past tense (`NoteActivity`).
    struct ActivityLine: Sendable {
        let id: String
    }

    /// Start a present-progressive activity line ("Suspending the macOS VM…"). **Every** in-progress
    /// transcript line goes through here rather than a plain note: `settled` is the past-tense line the
    /// row becomes, so it can't outlive its activity in present tense. `finishActivity` rewrites it with
    /// the real outcome as soon as the work ends; if that never happens (a throw nobody caught, a
    /// crash), the display projections settle it to `settled` at the next turn boundary anyway.
    private func beginActivity(
        _ text: String, settled: String, icon: String, narratesTool: Bool = false
    ) -> ActivityLine {
        let line = ActivityLine(id: UUID().uuidString)
        emit(
            .note(.activityStarted(
                id: line.id, text: text, settledText: settled, icon: icon,
                narratesTool: narratesTool)),
            nativeType: nil)
        return line
    }

    /// End an activity line with its outcome (`text`, past tense), which replaces the live line in
    /// place. A `nil` line (the activity was never narrated) is a no-op, so callers that only narrate
    /// some transitions can finish unconditionally.
    private func finishActivity(_ line: ActivityLine?, _ text: String, icon: String? = nil) {
        guard let line else { return }
        emit(.note(.activityFinished(id: line.id, text: text, icon: icon)), nativeType: nil)
    }

    /// Narrate a `mac_vm_control` / `linux_vm_control` / `linux_container` lifecycle transition into the
    /// transcript, so a suspend / shutdown / restart / kill (VMs) or a create / stop / remove
    /// (containers) shows up in chat the way the "Booting the … VM …" line does for a cold start.
    /// Emitted just before the (possibly slow) engine op runs; the caller finishes it with the outcome,
    /// and the tool reply still carries the settled-state message the agent reads. Callers gate this
    /// on the resource actually being in a state the op will change, so a no-op isn't narrated.
    private func beginLifecycleTransition(
        _ text: String, settled: String, icon: String
    ) -> ActivityLine {
        // `narratesTool` marks this as the pretty stand-in for the lifecycle tool's card, so the
        // transcript drops that redundant card and shows only this line (TranscriptProjection).
        beginActivity(text, settled: settled, icon: icon, narratesTool: true)
    }

    /// Start the "Running in the <label> VM: <command>" line for a VM exec.
    private func beginVMRun(label: String, command: String, longRunning: Bool) -> ActivityLine {
        let (present, past) =
            longRunning
            ? ("Starting a long-running process", "Started a long-running process")
            : ("Running", "Ran")
        let suffix = "in the \(label) VM: \(Self.oneLine(command))"
        return beginActivity("\(present) \(suffix)", settled: "\(past) \(suffix)", icon: "play.fill")
    }

    /// Finish a VM exec's run line: past tense, with a non-zero exit status called out, or a failure
    /// when the command never ran to an exit (`exitCode == nil`).
    private func finishVMRun(
        _ line: ActivityLine?, label: String, command: String, longRunning: Bool, exitCode: Int32?
    ) {
        let suffix = "in the \(label) VM: \(Self.oneLine(command))"
        guard let exitCode else {
            finishActivity(line, "Couldn't run \(suffix)", icon: "exclamationmark.triangle")
            return
        }
        let verb = longRunning ? "Started a long-running process" : "Ran"
        if exitCode == 0 {
            finishActivity(line, "\(verb) \(suffix)")
        } else {
            finishActivity(line, "\(verb) (exit \(exitCode)) \(suffix)")
        }
    }

    /// Format an error thrown while booting/reusing a session VM into an agent-facing message. When the
    /// boot was refused because the configured **maximum number of VMs is already running**
    /// (``MacVMError/concurrencyLimit``), surface that error's own clear, VM-type-neutral text so the
    /// agent is told the cap is reached (and to wait or free a VM) rather than reading it as an opaque
    /// failure. Any other error keeps the `<kind> VM error:` prefix so its origin stays obvious.
    private static func vmBootErrorMessage(_ error: Error, kind: String) -> String {
        if case MacVMError.concurrencyLimit = error {
            return String(describing: error)
        }
        return "\(kind) VM error: \(String(describing: error))"
    }

    /// Gate + run a `mac_vm_exec` call: it boots or reuses **this session's own** isolated macOS VM and
    /// runs the command through its vsock agent. The chat's project folders (``vmShares(_:sessionID:)``) are shared
    /// into the VM so the build sees the repo, mounted directly at their original absolute host paths. Because each session gets a distinct VM,
    /// there is no shared-host concurrency gate — parallel agents don't collide the way they do on
    /// `host_exec`. For the same reason the VM is disposable and can't escape onto the shared host,
    /// **Auto mode approves every call without prompting**; interactive sessions surface an explicit
    /// approval unless the user already chose "Allow for this session".
    /// What a chat's VM shares are selected from, captured once per registration (per chat run) and handed to each VM
    /// tool's handler by its own registration closure, so no handler reads a value another run's registration replaced
    /// (H3, finding S2 of .orchestra-notes/h3-delta-review-3.md): the run's worktree, the chat's own container spec (the
    /// parent a scratch container's mounts are selected from) and the recorded project root (`run.vmShareRoots.first`,
    /// as the `linux_container` registration passes it).
    struct VMShareInputs: Sendable {
        let worktree: String
        let parent: ContainerSpec?
        let recordedProjectRoot: String?

        init(_ run: NucleicPlatformToolRun) {
            worktree = run.worktree
            parent = run.container
            recordedProjectRoot = run.vmShareRoots.first
        }
    }

    /// The shares every session VM spec carries, and its working directory. Every spec builder must use this one list —
    /// the shares are fixed at boot, and a saved state only restores into an identical configuration.
    ///
    /// H3 (3.8, .orchestra-notes/h3-g-fix-4.md): decided at the hand-over, on every call, right before the spec reaches
    /// `ensureRunning`, by the scratch container's rule: the shares are the mounts of the chat's own container that
    /// `ScratchContainerMounts.select` selects (each at its host path, with the parent's read-only flag), checked as
    /// unmoved at this call, and the working directory is the canonical worktree inside one of them
    /// (`SessionController.vmSessionShares`). Read against the trust snapshot current at the call. Otherwise the call is
    /// refused (`refusal` is the message for the agent, no path) and no machine starts.
    private func vmShares(
        _ inputs: VMShareInputs, sessionID sid: SessionID
    ) -> (mounts: [MacVMSpec.Mount], workdir: String, refusal: String?) {
        let shares = SessionController.vmSessionShares(
            worktree: inputs.worktree, parent: inputs.parent, recordedProjectRoot: inputs.recordedProjectRoot,
            trust: HostGitTrust.current)
        if let refusal = shares.refusal {
            HostGitNotices.log(
                "hostgit.mount.refused session=\(sid.short) reason=\(refusal.rawValue)", dedupeKey: nil)
            return ([], "", Self.vmShareRefusalMessage())
        }
        // The share names a session VM has always used (`workspace`, `workspace-1`, ...), and the parent's access.
        let named = MacVMSpec.sessionMounts(shares.mounts.map(\.host))
        let mounts = zip(named, shares.mounts).map { share, parentMount in
            MacVMSpec.Mount(host: share.host, name: share.name, readOnly: parentMount.readOnly)
        }
        return (mounts, shares.workdir, nil)
    }

    /// The agent's message when a session VM is refused its shares (no path, no hash). One message for every reason;
    /// the reason is in the log line only.
    static func vmShareRefusalMessage() -> String {
        "The virtual machine was not started: it may share only the project folders this chat's own container shares, "
            + "and this chat's working folder is not inside one of them, one of them was moved or replaced, or this "
            + "chat has no container of its own on this Mac."
    }

    private func handleMacVMExecCall(
        _ call: MCPApprovalServer.MacVMExecCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMExecReply {
        guard let manager = macVMManager else {
            return .denied(message: "The macOS VM service is not available.")
        }
        // Every accepted call must justify why it needs the macOS VM; empty/vague is refused (reuse the
        // host_exec reason gate — same "deliberate escape hatch" intent).
        guard HostExecPolicy.isAcceptableReason(call.reason) else {
            return .denied(message: HostExecPolicy.missingReasonMessage())
        }

        // Auto mode waves every macOS-VM command through: the VM is isolated and disposable and can't
        // reach the shared host, so there's nothing a per-command prompt would protect.
        if !autoApprove, !macVMExecSessionGranted {
            let request = ApprovalRequest(
                id: .generate(),
                sessionID: sessionID ?? SessionID(rawValue: "unknown"),
                toolCallID: nil,
                toolName: MCPApprovalServer.qualifiedMacVMExecToolName,
                input: .object([
                    "command": .string(call.command),
                    "reason": .string(call.reason),
                    "long_running": .bool(call.longRunning),
                ]),
                title: "\(call.longRunning ? "Start in" : "Run in") macOS VM: \(Self.oneLine(call.command))",
                risk: .hostExec,
                createdAt: configuration.now())
            emit(.approvalRequested(request), nativeType: "mcp/tools/call")
            let resolved = await approvals.waitForDecision(request)
            emit(.approvalResolved(resolved), nativeType: nil)
            switch resolved.decision {
            case .deny(let reason):
                return .denied(message: reason ?? "The user denied running in the macOS VM.")
            case .cancelRun:
                interruptRequested = true
                await cancelRun()
                return .denied(message: "The user cancelled the run.")
            case .allowAlways:
                macVMExecSessionGranted = true
            case .allow:
                break
            }
        }

        guard let sid = sessionID else {
            return .denied(message: "No active session for the macOS VM.")
        }
        let vmName = MacVMManager.vmName(for: sid)
        // Boot mounts the custom-tagged share directly here and fails readiness if attachment fails.
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let guestWorkdir = shares.workdir
        // Honor the user's configured per-session VM resources + SSH account (Settings ▸ Virtual
        // Machines), not the bare `MacVMSpec` defaults.
        let spec = MacVMSpec(
            name: vmName,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: shares.mounts,
            workdir: guestWorkdir,
            sshUser: MacVMSettings.sshUser,
            computerUse: macVMComputerAllowed)
        // Another device lends the guest (C5 §8.20) when this Mac should not boot one: the command
        // runs there on the session's checkout, and nothing below happens on this Mac.
        if let leased = await leasedVMExecReply(
            call, guestOS: .macOS, vmName: vmName, workdir: guestWorkdir, refused: false)
        {
            return leased
        }
        // The in-flight activity lines, so the catch below can end whichever one the failure cut off.
        var bootLine: ActivityLine?
        var runLine: ActivityLine?
        do {
            // Narrate the wait so a cold start doesn't read as a hang (mirrors the host-command wait
            // notes): a fresh clone's first boot can take a couple of minutes — see
            // MacVMEngine.performBoot. Only announce the boot when the VM isn't already up; a reuse is
            // quick and needs no note.
            let alreadyRunning = await manager.isRunning(name: vmName)
            // Read paused state before the boot: `ensureRunning` thaws a suspended VM, and a suspended
            // VM already reads as running, so capture it now to tell a resume from a plain reuse.
            let wasPaused = await manager.isPaused(name: vmName)
            if !alreadyRunning {
                bootLine = beginActivity(
                    "Booting the macOS VM (a first boot can take a couple of minutes)…",
                    settled: "Booted the macOS VM.", icon: "hourglass")
            }
            // First call boots the VM (a fresh clone can take a couple of minutes); later calls reuse it.
            let (name, _) = try await manager.ensureRunning(spec)
            markActiveVM(name: name, isLinux: false)
            defer { Task { await manager.finished(name: name) } }  // re-arm the idle timer after the turn
            await announceVMOpened(
                wasRunning: alreadyRunning, wasPaused: wasPaused, label: "macOS",
                manager: manager, name: name, finishing: bootLine)
            bootLine = nil
            runLine = beginVMRun(label: "macOS", command: call.command, longRunning: call.longRunning)
            // Bound the wait with the same timeout host_exec uses: a guest command that never exits (a
            // foregrounded server, a stdin-blocked process, a long build piped through `| tail`) must not
            // wedge the tool call forever — the exec vsock channel has no timeout of its own. On timeout
            // the guest process is signalled and the agent gets its partial output plus a note.
            let logPath = call.longRunning ? Self.longRunningVMLogPath() : nil
            let result = try await manager.run(
                name: name, command: call.command, workdir: guestWorkdir,
                timeoutNanos: configuration.hostCommandTimeoutNanos,
                longRunning: call.longRunning, logPath: logPath)
            finishVMRun(
                runLine, label: "macOS", command: call.command, longRunning: call.longRunning,
                exitCode: result.exitCode)
            // Pull hydrashell's spooled shell-event batches out of the guest and into the feed (HYDRASHELL.md M5).
            await drainVMShellEvents(vmName: name, environment: .macVM(name: name))
            if call.longRunning, result.exitCode == 0, let logPath,
                let pid = Self.longRunningPID(from: result.stdout)
            {
                return .started(pid: pid, logPath: logPath)
            }
            return .ran(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
        } catch {
            finishActivity(bootLine, "Couldn't boot the macOS VM.", icon: "exclamationmark.triangle")
            finishVMRun(
                runLine, label: "macOS", command: call.command, longRunning: call.longRunning,
                exitCode: nil)
            // The VM cap turned this Mac away: a lender with a free slot can still run it.
            if case MacVMError.concurrencyLimit = error,
                let leased = await leasedVMExecReply(
                    call, guestOS: .macOS, vmName: vmName, workdir: guestWorkdir, refused: true)
            {
                return leased
            }
            return .denied(message: Self.vmBootErrorMessage(error, kind: "macOS"))
        }
    }

    /// Perform one `mac_vm_computer` computer-use action against this session's macOS VM and return the
    /// post-action screenshot (as an MCP image the model sees) plus a short summary. Boots/reuses the
    /// SAME VM `mac_vm_exec` uses. Unlike `host_exec`/`mac_vm_exec`, actions are NOT individually
    /// approval-gated — a per-click prompt would make a navigation loop unusable, and the blast radius
    /// is the agent's own disposable VM. Exposure (the tool being advertised at all) is the opt-in gate.
    private func handleMacVMComputerCall(
        _ call: MCPApprovalServer.MacVMComputerCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMComputerReply {
        guard let manager = macVMManager else {
            return .denied(message: "The macOS VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the macOS VM.")
        }
        let vmName = MacVMManager.vmName(for: sid)
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let spec = MacVMSpec(
            name: vmName,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: shares.mounts,
            workdir: shares.workdir,  // the re-created identical host path (see MacVMEngine+HostPaths)
            sshUser: MacVMSettings.sshUser,
            computerUse: macVMComputerAllowed)
        do {
            let alreadyRunning = await manager.isRunning(name: vmName)
            // Read paused state before the boot: `ensureRunning` thaws a suspended VM, and a suspended
            // VM already reads as running, so capture it now to tell a resume from a plain reuse.
            let wasPaused = await manager.isPaused(name: vmName)
            let (name, _) = try await manager.ensureRunning(spec)
            markActiveVM(name: name, isLinux: false)
            defer { Task { await manager.finished(name: name) } }
            await announceVMOpened(
                wasRunning: alreadyRunning, wasPaused: wasPaused, label: "macOS",
                manager: manager, name: name)
            let (image, summary) = try await manager.performComputerAction(
                name: name, action: call.action, x: call.x, y: call.y, text: call.text,
                ref: call.ref, value: call.value, url: call.url,
                scrollDirection: call.scrollDirection, scrollAmount: call.scrollAmount,
                durationMs: call.durationMs)
            return .ok(text: summary, imageBase64: image)
        } catch {
            return .denied(message: Self.vmBootErrorMessage(error, kind: "macOS"))
        }
    }

    /// Handle a `mac_vm_computer_batch` call: boot/reuse this session's macOS VM once, then run every
    /// step in order. Delegates to ``performComputerBatch`` after building the macOS VM spec.
    private func handleMacVMComputerBatchCall(
        _ call: MCPApprovalServer.MacVMComputerBatchCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMComputerBatchReply {
        guard let manager = macVMManager else {
            return .denied(message: "The macOS VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the macOS VM.")
        }
        let vmName = MacVMManager.vmName(for: sid)
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let spec = MacVMSpec(
            name: vmName,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: shares.mounts,
            workdir: shares.workdir,  // the re-created identical host path (see MacVMEngine+HostPaths)
            sshUser: MacVMSettings.sshUser,
            computerUse: macVMComputerAllowed)
        return await performComputerBatch(
            call, manager: manager, spec: spec, vmName: vmName, kind: "macOS", isLinux: false)
    }

    /// Run a computer-use batch against an already-specced VM: boot/reuse it once, perform each step in
    /// order over the same GUI channel, and collect a per-step outcome. Shared by the macOS and Linux
    /// batch handlers — only the spec, VM name, `kind` label, and active-name setter differ. On a step
    /// error it records the failure and, when `stop_on_error` is set, stops without attempting the rest.
    /// When `screenshot_each_step` is off, only the last captured screenshot is kept (the final state),
    /// so the reply carries a single image; otherwise every step keeps its own.
    private func performComputerBatch(
        _ call: MCPApprovalServer.MacVMComputerBatchCall,
        manager: MacVMManager, spec: MacVMSpec, vmName: String, kind: String, isLinux: Bool
    ) async -> MCPApprovalServer.MacVMComputerBatchReply {
        do {
            let alreadyRunning = await manager.isRunning(name: vmName)
            // Read paused state before the boot: `ensureRunning` thaws a suspended VM, and a suspended
            // VM already reads as running, so capture it now to tell a resume from a plain reuse.
            let wasPaused = await manager.isPaused(name: vmName)
            let (name, _) = try await manager.ensureRunning(spec)
            markActiveVM(name: name, isLinux: isLinux)
            defer { Task { await manager.finished(name: name) } }
            await announceVMOpened(
                wasRunning: alreadyRunning, wasPaused: wasPaused, label: kind,
                manager: manager, name: name)

            // Capture the screenshot each step returns; post-filter below keeps only what was asked for.
            typealias Raw = (index: Int, action: String, summary: String, image: String?, failed: Bool)
            var raw: [Raw] = []
            var stoppedAtError = false
            for (index, step) in call.steps.enumerated() {
                do {
                    let (image, summary) = try await manager.performComputerAction(
                        name: name, action: step.action, x: step.x, y: step.y, text: step.text,
                        ref: step.ref, value: step.value, url: step.url,
                        scrollDirection: step.scrollDirection, scrollAmount: step.scrollAmount,
                        durationMs: step.durationMs)
                    raw.append((index, step.action, summary, image, false))
                } catch {
                    raw.append((
                        index, step.action, Self.vmBootErrorMessage(error, kind: kind), nil, true))
                    if call.stopOnError {
                        stoppedAtError = true
                        break
                    }
                }
                if let delay = call.stepDelayMs, delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                }
            }

            // Only the FINAL screenshot is kept unless the agent asked for one per step — the last step
            // that actually produced an image is the current on-screen state.
            let lastImageIndex = raw.last(where: { $0.image != nil })?.index
            let steps = raw.map { r in
                let keep = call.screenshotEachStep || r.index == lastImageIndex
                return MCPApprovalServer.MacVMComputerBatchReply.StepOutcome(
                    index: r.index, action: r.action, summary: r.summary,
                    imageBase64: keep ? r.image : nil, failed: r.failed)
            }
            return .ran(steps: steps, stoppedAtError: stoppedAtError)
        } catch {
            return .denied(message: Self.vmBootErrorMessage(error, kind: kind))
        }
    }

    /// Handle a `mac_vm_clear_notifications` call: dismiss the macOS VM's on-screen notifications by
    /// killing the guest's NotificationCenter (which relaunches clean). Not approval-gated — like the
    /// computer-use actions it only touches the agent's own disposable VM. Boots/reuses the SAME VM
    /// `mac_vm_exec`/`mac_vm_computer` use, then runs the fixed command over the exec channel.
    private func handleMacVMClearNotificationsCall(
        shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMExecReply {
        guard let manager = macVMManager else {
            return .denied(message: "The macOS VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the macOS VM.")
        }
        let vmName = MacVMManager.vmName(for: sid)
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let spec = MacVMSpec(
            name: vmName,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: shares.mounts,
            workdir: shares.workdir,  // the re-created identical host path (see MacVMEngine+HostPaths)
            sshUser: MacVMSettings.sshUser,
            computerUse: macVMComputerAllowed)
        do {
            let alreadyRunning = await manager.isRunning(name: vmName)
            // Read paused state before the boot: `ensureRunning` thaws a suspended VM, and a suspended
            // VM already reads as running, so capture it now to tell a resume from a plain reuse.
            let wasPaused = await manager.isPaused(name: vmName)
            let (name, _) = try await manager.ensureRunning(spec)
            markActiveVM(name: name, isLinux: false)
            defer { Task { await manager.finished(name: name) } }
            await announceVMOpened(
                wasRunning: alreadyRunning, wasPaused: wasPaused, label: "macOS",
                manager: manager, name: name)
            let line = beginActivity(
                "Clearing notifications in the macOS VM…",
                settled: "Cleared notifications in the macOS VM.", icon: "bell.slash")
            // `killall` exits non-zero when NotificationCenter isn't running (nothing to clear) — that's
            // a success for our purposes, so swallow it and report exit 0 with an empty banner list.
            // Not background work: this rides the computer-use flow (its effect is on the watched
            // screen), so it must not flip the monitor's "Working in the background…" overlay on.
            let result: (exitCode: Int32, stdout: String, stderr: String)
            do {
                result = try await manager.run(
                    name: name, command: "killall NotificationCenter", workdir: nil,
                    asBackgroundWork: false)
            } catch {
                finishActivity(
                    line, "Couldn't clear notifications in the macOS VM.",
                    icon: "exclamationmark.triangle")
                throw error
            }
            finishActivity(line, "Cleared notifications in the macOS VM.")
            return .ran(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
        } catch {
            return .denied(message: Self.vmBootErrorMessage(error, kind: "macOS"))
        }
    }

    /// Gate a `mac_vm_request_operator` call: the agent asks the *user* to operate this session's macOS
    /// VM by hand for a step only a human can clear (CAPTCHA / login / interactive dialog). Modeled on
    /// `handleHostExecCall` — surface an approval carrying the agent's (unverified) `reason` +
    /// `instructions`, and suspend until the user finishes or declines. The VM is booted/kept alive for
    /// the whole hand-off so the interactive host-side surface exists when the user opens the viewer; the
    /// in-app card + walkthrough popup drive the viewer and resolve this approval. Never auto-approved.
    private func handleMacVMOperatorCall(
        _ call: MCPApprovalServer.MacVMOperatorCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMOperatorReply {
        guard let manager = macVMManager else {
            return .denied(message: "The macOS VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the macOS VM.")
        }
        // The user needs to know what to do — an empty instruction set is refused (the agent retries
        // with real instructions), and the reason must justify why a human is required (reuse the
        // host_exec reason gate — same "deliberate, well-explained" intent).
        let instructions = call.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instructions.isEmpty else {
            return .denied(
                message: "Provide `instructions`: exactly what the user should do in the VM.")
        }
        guard HostExecPolicy.isAcceptableReason(call.reason) else {
            return .denied(message: HostExecPolicy.missingReasonMessage())
        }

        // Boot/reuse this session's VM with the computer-use surface so the viewer the user opens is
        // the real, interactive guest. `ensureRunning` marks the turn busy (disarming the idle timer);
        // the matching `finished` runs only when this handler returns — i.e. after the user is done — so
        // the VM stays alive for the whole hand-off.
        let vmName = MacVMManager.vmName(for: sid)
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let spec = MacVMSpec(
            name: vmName,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: shares.mounts,
            workdir: shares.workdir,  // the re-created identical host path (see MacVMEngine+HostPaths)
            sshUser: MacVMSettings.sshUser,
            computerUse: macVMComputerAllowed)
        let runningName: String
        do {
            let alreadyRunning = await manager.isRunning(name: vmName)
            // Read paused state before the boot: `ensureRunning` thaws a suspended VM, and a suspended
            // VM already reads as running, so capture it now to tell a resume from a plain reuse.
            let wasPaused = await manager.isPaused(name: vmName)
            let (name, _) = try await manager.ensureRunning(spec)
            runningName = name
            markActiveVM(name: name, isLinux: false)
            await announceVMOpened(
                wasRunning: alreadyRunning, wasPaused: wasPaused, label: "macOS",
                manager: manager, name: name)
        } catch {
            return .denied(message: Self.vmBootErrorMessage(error, kind: "macOS"))
        }
        defer { Task { await manager.finished(name: runningName) } }

        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sid,
            toolCallID: nil,
            toolName: MCPApprovalServer.qualifiedMacVMOperatorToolName,
            input: .object([
                "reason": .string(call.reason),
                "instructions": .string(instructions),
                // The VM the viewer should open, so the in-app card can present the right guest.
                "vm_name": .string(runningName),
            ]),
            title: "VM help needed: \(Self.oneLine(instructions))",
            // Reuse the host-exec risk so the request is always surfaced, never auto-approved, and
            // offers no "Allow Always" — each hand-off is a one-off. The card is chosen by toolName.
            risk: .hostExec,
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .deny(let reason):
            return .denied(message: reason ?? "The user declined to operate the VM.")
        case .cancelRun:
            interruptRequested = true
            await cancelRun()
            return .denied(message: "The user cancelled the run.")
        case .allow(let updatedInput):
            // The walkthrough popup resolves with {completed, note}; default to completed when absent
            // (a plain Allow with no payload reads as "the user handled it").
            let completed = updatedInput?["completed"]?.boolValue ?? true
            let note = updatedInput?["note"]?.stringValue ?? ""
            return .resolved(completed: completed, note: note)
        case .allowAlways:
            return .resolved(completed: true, note: "")
        }
    }

    /// Gate + run a `linux_vm_exec` call: boots/reuses this session's isolated **Linux** VM (the
    /// lighter, faster-booting sibling of the macOS VM) and runs the command inside it over the vsock
    /// agent. The repo is shared in over virtiofs; because the Linux base has no automount, the handler
    /// mounts the share on demand and runs from it. Gated like `mac_vm_exec` — approved per call (or per
    /// session), never auto-approved through Claude's path; Auto mode waves it through (the VM is
    /// isolated and disposable).
    private func handleLinuxVMExecCall(
        _ call: MCPApprovalServer.MacVMExecCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMExecReply {
        guard let manager = macVMManager else {
            return .denied(message: "The Linux VM service is not available.")
        }
        guard HostExecPolicy.isAcceptableReason(call.reason) else {
            return .denied(message: HostExecPolicy.missingReasonMessage())
        }
        if !autoApprove, !linuxVMExecSessionGranted {
            let request = ApprovalRequest(
                id: .generate(),
                sessionID: sessionID ?? SessionID(rawValue: "unknown"),
                toolCallID: nil,
                toolName: MCPApprovalServer.qualifiedLinuxVMExecToolName,
                input: .object([
                    "command": .string(call.command),
                    "reason": .string(call.reason),
                    "long_running": .bool(call.longRunning),
                ]),
                title: "\(call.longRunning ? "Start in" : "Run in") Linux VM: \(Self.oneLine(call.command))",
                risk: .hostExec,
                createdAt: configuration.now())
            emit(.approvalRequested(request), nativeType: "mcp/tools/call")
            let resolved = await approvals.waitForDecision(request)
            emit(.approvalResolved(resolved), nativeType: nil)
            switch resolved.decision {
            case .deny(let reason):
                return .denied(message: reason ?? "The user denied running in the Linux VM.")
            case .cancelRun:
                interruptRequested = true
                await cancelRun()
                return .denied(message: "The user cancelled the run.")
            case .allowAlways:
                linuxVMExecSessionGranted = true
            case .allow:
                break
            }
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the Linux VM.")
        }
        let vmName = MacVMManager.linuxVMName(for: sid)
        // The Linux base does NOT automount virtiofs (its fstab carries only root — see
        // guest/linux-base/bootstrap/init), so mount the session share on demand and run from it.
        // `nucleicshare` is the fixed virtiofs tag both sides agree on (MacVMEngine+LinuxConfig).
        let guestMountRoot = "/mnt/nucleic"
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let mounts = shares.mounts
        // Run from the re-created **identical host path** — host-path re-creation bind-mounts the share
        // there at boot (see MacVMEngine+HostPaths), so artifacts that hardcode it resolve — falling
        // back to the share path then the mount root, since that re-creation is best-effort.
        let guestWorkdir = shares.workdir
        // Where the worktree sits inside the share root (under the project-root share, not its own).
        let sharePath = MacVMSpec.linuxSharePath(
            for: guestWorkdir, mounts: mounts, shareRoot: guestMountRoot) ?? guestMountRoot
        let spec = MacVMSpec(
            name: vmName,
            os: .linux,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: mounts,
            workdir: guestWorkdir,
            sshUser: MacVMSettings.sshUser,
            computerUse: linuxVMComputerAllowed)
        // Another device lends the guest (C5 §8.20) when this Mac should not boot one: the command
        // runs there on the session's checkout (mounted at the owner's worktree path, so the
        // share-mount preparation below is a local-VM concern and is skipped).
        if let leased = await leasedVMExecReply(
            call, guestOS: .linux, vmName: vmName, workdir: guestWorkdir, refused: false)
        {
            return leased
        }
        // The in-flight activity lines, so the catch below can end whichever one the failure cut off.
        var bootLine: ActivityLine?
        var runLine: ActivityLine?
        do {
            let alreadyRunning = await manager.isRunning(name: vmName)
            // Read paused state before the boot: `ensureRunning` thaws a suspended VM, and a suspended
            // VM already reads as running, so capture it now to tell a resume from a plain reuse.
            let wasPaused = await manager.isPaused(name: vmName)
            if !alreadyRunning {
                bootLine = beginActivity(
                    "Booting the Linux VM (a first boot can take a couple of minutes)…",
                    settled: "Booted the Linux VM.", icon: "hourglass")
            }
            let (name, _) = try await manager.ensureRunning(spec)
            markActiveVM(name: name, isLinux: true)
            defer { Task { await manager.finished(name: name) } }
            await announceVMOpened(
                wasRunning: alreadyRunning, wasPaused: wasPaused, label: "Linux",
                manager: manager, name: name, finishing: bootLine)
            bootLine = nil
            runLine = beginVMRun(label: "Linux", command: call.command, longRunning: call.longRunning)
            let mountPrep =
                "mkdir -p \(guestMountRoot); mountpoint -q \(guestMountRoot) 2>/dev/null || "
                + "mount -t virtiofs nucleicshare \(guestMountRoot) 2>/dev/null || true; "
            let wrapped = mountPrep
                + MacVMSpec.workdirPrefix([guestWorkdir, sharePath, guestMountRoot])
                + call.command
            let logPath = call.longRunning ? Self.longRunningVMLogPath() : nil
            let result = try await manager.run(
                name: name, command: wrapped, workdir: nil,
                longRunning: call.longRunning, logPath: logPath)
            finishVMRun(
                runLine, label: "Linux", command: call.command, longRunning: call.longRunning,
                exitCode: result.exitCode)
            // Pull hydrashell's spooled shell-event batches out of the guest and into the feed (HYDRASHELL.md M4).
            await drainVMShellEvents(vmName: name, environment: .linuxVM(name: name))
            if call.longRunning, result.exitCode == 0, let logPath,
                let pid = Self.longRunningPID(from: result.stdout)
            {
                return .started(pid: pid, logPath: logPath)
            }
            return .ran(exitCode: result.exitCode, stdout: result.stdout, stderr: result.stderr)
        } catch {
            finishActivity(bootLine, "Couldn't boot the Linux VM.", icon: "exclamationmark.triangle")
            finishVMRun(
                runLine, label: "Linux", command: call.command, longRunning: call.longRunning,
                exitCode: nil)
            // The VM cap turned this Mac away: a lender with a free slot can still run it.
            if case MacVMError.concurrencyLimit = error,
                let leased = await leasedVMExecReply(
                    call, guestOS: .linux, vmName: vmName, workdir: guestWorkdir, refused: true)
            {
                return leased
            }
            return .denied(message: Self.vmBootErrorMessage(error, kind: "Linux"))
        }
    }

    /// After a `linux_vm_exec`/`mac_vm_exec`, poll the guest for hydrashell's spooled shell-event batches and
    /// forward them through the shared `ConflictCoordinator` — the same seam ``handleShellReport(_:)``
    /// uses for the container surface (docs/HYDRASHELL.md §6.2, §7.4, §7.5). hydrashell inside a VM spools rather
    /// than POSTing, so this host poll is what lands VM shell/data-flow events in the feed. Guest-OS
    /// agnostic: the drain op speaks the same wire on both the Linux and macOS agents. Best-effort:
    /// no-ops without a manager/coordinator/session, and each drained batch reuses `parseShellBatch`
    /// unchanged (the batch's own `sessionId` may be absent, so the backend's session id is
    /// authoritative — as in `handleShellReport`).
    private func drainVMShellEvents(vmName: String, environment: HydrashellEnvironment) async {
        guard let manager = macVMManager, let sessionID, let conflictCoordinator else { return }
        let batches = await manager.drainShellEvents(name: vmName)
        for batch in batches {
            let calls = MCPApprovalServer.parseShellBatch(batch).map { $0.attributed(to: environment) }
            await conflictCoordinator.observeShellEvents(sessionID: sessionID, calls: calls)
        }
    }

    /// Record which VM this session just activated and make sure the background drain poller is
    /// running. Every site that boots/reuses a VM goes through here, so the poller starts on the
    /// first VM touch of the session regardless of which tool (exec, computer, computer-batch) got
    /// there first — including the GUI paths, whose emissions have no exec behind them to drain them.
    private func markActiveVM(name: String, isLinux: Bool) {
        if isLinux { activeLinuxVMName = name } else { activeMacVMName = name }
        startVMShellDrainPoller()
    }

    /// Start the background poller that drains hydrashell's spool from this session's running VMs
    /// (docs/HYDRASHELL.md §6.2). Idempotent — the first VM activation starts it and it then runs for the
    /// life of the session.
    ///
    /// The post-exec drains in the `*_vm_exec` handlers stay as the correctness anchor (they
    /// guarantee a drain the instant a command finishes); this poller exists for everything those
    /// can't reach. hydrashell spools continuously, but a drain only happened when an exec *returned* — so
    /// a long build's events stayed invisible until it finished, and anything emitted with no exec
    /// behind it (boot, readiness, provisioning, `*_vm_computer` GUI actions, background processes,
    /// the tail of a turn) sat in the spool until some later exec happened to sweep it up, which also
    /// mis-attributed it to whichever exec did the sweeping.
    private func startVMShellDrainPoller() {
        guard vmShellDrainTask == nil else { return }
        vmShellDrainTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.vmShellDrainIntervalNanos)
                if Task.isCancelled { return }
                guard let self else { return }
                await self.drainActiveVMShellEvents()
            }
        }
    }

    /// Drain whichever of this session's VMs are actually running, attributing each guest's batches
    /// to its own environment. Skips a **paused** VM: a suspended guest has no agent to answer, and
    /// the drain deliberately does not touch the manager's idle bookkeeping, so polling never keeps a
    /// VM awake or fights the idle-suspend timer.
    private func drainActiveVMShellEvents() async {
        guard let manager = macVMManager else { return }
        var targets: [(name: String, environment: HydrashellEnvironment)] = []
        if let name = activeMacVMName { targets.append((name, .macVM(name: name))) }
        if let name = activeLinuxVMName { targets.append((name, .linuxVM(name: name))) }
        for target in targets {
            // A suspended VM reads as running, so both checks are needed to tell it from a live one.
            guard await manager.isRunning(name: target.name) else { continue }
            let paused = await manager.isPaused(name: target.name)
            guard !paused else { continue }
            await drainVMShellEvents(vmName: target.name, environment: target.environment)
        }
    }

    /// Perform one `linux_vm_computer` action against this session's Linux VM and return the
    /// post-action screenshot. Boots/reuses the SAME VM `linux_vm_exec` uses. Not per-action gated —
    /// exposure is the opt-in boundary (the blast radius is the agent's own disposable VM).
    private func handleLinuxVMComputerCall(
        _ call: MCPApprovalServer.MacVMComputerCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMComputerReply {
        guard let manager = macVMManager else {
            return .denied(message: "The Linux VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the Linux VM.")
        }
        let vmName = MacVMManager.linuxVMName(for: sid)
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let spec = MacVMSpec(
            name: vmName,
            os: .linux,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: shares.mounts,
            workdir: shares.workdir,  // the re-created identical host path (see MacVMEngine+HostPaths)
            sshUser: MacVMSettings.sshUser,
            computerUse: linuxVMComputerAllowed)
        do {
            let alreadyRunning = await manager.isRunning(name: vmName)
            // Read paused state before the boot: `ensureRunning` thaws a suspended VM, and a suspended
            // VM already reads as running, so capture it now to tell a resume from a plain reuse.
            let wasPaused = await manager.isPaused(name: vmName)
            let (name, _) = try await manager.ensureRunning(spec)
            markActiveVM(name: name, isLinux: true)
            defer { Task { await manager.finished(name: name) } }
            await announceVMOpened(
                wasRunning: alreadyRunning, wasPaused: wasPaused, label: "Linux",
                manager: manager, name: name)
            let (image, summary) = try await manager.performComputerAction(
                name: name, action: call.action, x: call.x, y: call.y, text: call.text,
                ref: call.ref, value: call.value, url: call.url,
                scrollDirection: call.scrollDirection, scrollAmount: call.scrollAmount,
                durationMs: call.durationMs)
            return .ok(text: summary, imageBase64: image)
        } catch {
            return .denied(message: Self.vmBootErrorMessage(error, kind: "Linux"))
        }
    }

    /// Handle a `linux_vm_computer_batch` call: the Linux sibling of ``handleMacVMComputerBatchCall`` —
    /// build the Linux VM spec, then run every step in order via ``performComputerBatch``.
    private func handleLinuxVMComputerBatchCall(
        _ call: MCPApprovalServer.MacVMComputerBatchCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.MacVMComputerBatchReply {
        guard let manager = macVMManager else {
            return .denied(message: "The Linux VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the Linux VM.")
        }
        let vmName = MacVMManager.linuxVMName(for: sid)
        let shares = vmShares(shareInputs, sessionID: sid)
        if let message = shares.refusal { return .denied(message: message) }
        let spec = MacVMSpec(
            name: vmName,
            os: .linux,
            cpus: MacVMSettings.vmCPUs,
            memoryGiB: MacVMSettings.vmMemoryGiB,
            mounts: shares.mounts,
            workdir: shares.workdir,  // the re-created identical host path (see MacVMEngine+HostPaths)
            sshUser: MacVMSettings.sshUser,
            computerUse: linuxVMComputerAllowed)
        return await performComputerBatch(
            call, manager: manager, spec: spec, vmName: vmName, kind: "Linux", isLinux: true)
    }

    /// Handle a `mac_vm_control` call: apply one lifecycle op to this session's macOS VM.
    private func handleMacVMControlCall(
        _ call: MCPApprovalServer.VMControlCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.VMControlReply {
        guard let manager = macVMManager else {
            return .denied(message: "The macOS VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the macOS VM.")
        }
        return await performVMControl(
            op: call.op, vmName: MacVMManager.vmName(for: sid), label: "macOS", manager: manager,
            shareInputs: shareInputs, sessionID: sid)
    }

    /// Handle a `linux_vm_control` call: the Linux-VM sibling of ``handleMacVMControlCall(_:)``.
    private func handleLinuxVMControlCall(
        _ call: MCPApprovalServer.VMControlCall, shareInputs: VMShareInputs
    ) async -> MCPApprovalServer.VMControlReply {
        guard let manager = macVMManager else {
            return .denied(message: "The Linux VM service is not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for the Linux VM.")
        }
        return await performVMControl(
            op: call.op, vmName: MacVMManager.linuxVMName(for: sid), label: "Linux", manager: manager,
            shareInputs: shareInputs, sessionID: sid)
    }

    /// Shared core for `mac_vm_control` / `linux_vm_control`: apply one lifecycle `op` to the named
    /// per-session VM. Not approval-gated — the blast radius is the agent's own disposable VM (exposure
    /// is the opt-in boundary, like the computer-use tools), and these ops only change that VM's power
    /// state. `label` is the guest-OS word ("macOS" / "Linux") used in the notes and messages.
    ///
    /// H3: the manager's `resume(name:)` and `restart(name:)` make the engine open a machine's shares again by path,
    /// with the share list stored at its last start and no fresh check, and a suspend racing a resume can turn a thaw
    /// into exactly that (finding S1 of .orchestra-notes/h3-delta-review-3.md). So neither is ever called here. `resume`
    /// and `restart` run the same check as a start (`vmShares`) first and are refused with the same `.denied` message.
    /// When it passes, `resume` leaves the machine suspended, paused in memory or saved to disk alike, and says so: the
    /// next tool call builds a fresh spec, checks it and calls `ensureRunning`, which thaws a machine paused in memory
    /// in place (it reopens no share) and restores a saved one through `performBoot` (its saved share list compared with
    /// the fresh one). `restart` stops the machine (`vmControlStoppedInstead`, after a bounded `sync` in a Linux guest);
    /// the next tool call boots it with a freshly checked list. `status`, `stop`, `suspend`, `kill` open nothing.
    private func performVMControl(
        op rawOp: String, vmName: String, label: String, manager: MacVMManager,
        shareInputs: VMShareInputs, sessionID sid: SessionID
    ) async -> MCPApprovalServer.VMControlReply {
        let op = rawOp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch op {
        case "status":
            // Check suspension FIRST: a guest suspended **to disk** freed its slot and so reads as
            // not-running (`isRunning` means "occupies a live slot"), but its saved state makes it
            // fully resumable — reporting it "stopped" would tell the agent its state is already gone.
            if await manager.isPaused(name: vmName) {
                return .ok(
                    state: "suspended",
                    message: "The \(label) VM is suspended; the next command restores it from its saved "
                        + "state (it boots fresh if this chat's shared folders changed).")
            }
            if await manager.isRunning(name: vmName) {
                return .ok(state: "running", message: "The \(label) VM is running.")
            }
            let exists = await manager.exists(name: vmName)
            return .ok(
                state: exists ? "stopped" : "absent",
                message: exists
                    ? "The \(label) VM is stopped; its disk is kept, so the next command reboots it."
                    : "No \(label) VM exists yet for this session.")

        case "stop":
            // Narrate an actual shutdown; stopping an already-down VM changes nothing.
            var line: ActivityLine?
            if await manager.isRunning(name: vmName) {
                line = beginLifecycleTransition(
                    "Shutting down the \(label) VM…", settled: "Shut down the \(label) VM.",
                    icon: "power")
            }
            await manager.stop(name: vmName)
            finishActivity(line, "Shut down the \(label) VM.")
            return .ok(
                state: "stopped",
                message: "Stopped the \(label) VM (freed its RAM; the next command reboots it).")

        case "suspend":
            // Narrate only when there's a live, un-paused VM to freeze (a suspended VM still reads as
            // running, so exclude the already-paused case).
            var line: ActivityLine?
            if await manager.isRunning(name: vmName), await !manager.isPaused(name: vmName) {
                line = beginLifecycleTransition(
                    "Suspending the \(label) VM…", settled: "Suspended the \(label) VM.",
                    icon: "pause.circle")
            }
            let paused = await manager.suspend(name: vmName)
            finishActivity(
                line, paused ? "Suspended the \(label) VM." : "Couldn't suspend the \(label) VM.")
            return paused
                ? .ok(
                    state: "suspended",
                    message: "Suspended the \(label) VM (state saved to disk, its RAM and VM slot "
                        + "freed; the next command restores it where it left off, and tells you if "
                        + "the state could not be restored or its shared folders changed).")
                : .denied(message: "The \(label) VM isn't running, so there's nothing to suspend.")

        case "resume":
            // Never the manager's `resume(name:)` (finding S1): whether paused in memory or saved to disk, the state
            // can change between this read and that call, and a disk resume reopens the stored share list unchecked.
            // Check as for a start; on a pass the machine stays as it is and the next VM tool call continues it through
            // the checked start path (`ensureRunning` thaws a machine paused in memory without reopening a share, and
            // restores a saved one only when its saved share list equals the fresh, checked one). The announcement of
            // the thaw, and of a state that could not be restored, comes with that call (`announceVMOpened`).
            guard await manager.isPaused(name: vmName) else {
                return .denied(message: "The \(label) VM isn't suspended.")
            }
            if let message = vmControlShareRefusal(shareInputs, sessionID: sid) {
                return .denied(message: message)
            }
            return .ok(
                state: "suspended",
                message: "The \(label) VM stays suspended until your next command, which continues it where it left "
                    + "off (it boots fresh instead if its saved state can't be restored or this chat's shared folders "
                    + "changed).")

        case "restart":
            guard await manager.exists(name: vmName) else {
                return .denied(
                    message: "No \(label) VM exists yet to restart — run a command to boot one first.")
            }
            // The engine's restart boots the stored share list again by path (live, suspended or stopped alike):
            // check as for a start; on a pass stop the machine (engine `stop` also deletes a saved state and its
            // manifest, so nothing comes back from the old save) and the next command boots it with a fresh list.
            if let message = vmControlShareRefusal(shareInputs, sessionID: sid) {
                return .denied(message: message)
            }
            return await vmControlStoppedInstead(
                vmName: vmName, label: label, manager: manager, syncFirst: label == "Linux")

        case "kill", "remove":
            // Narrate only when there's a clone to delete.
            var line: ActivityLine?
            if await manager.exists(name: vmName) {
                line = beginLifecycleTransition(
                    "Killing the \(label) VM…", settled: "Killed the \(label) VM.", icon: "trash")
            }
            let removed = await manager.remove(name: vmName)
            finishActivity(line, "Killed the \(label) VM.")
            return .ok(
                state: "removed",
                message: removed
                    ? "Killed the \(label) VM and deleted its disk clone (the next command boots a "
                        + "fresh one)."
                    : "No \(label) VM clone remained to kill.")

        default:
            return .denied(
                message: "Unknown op '\(rawOp)'. Use status, stop, suspend, resume, restart, or kill.")
        }
    }

    /// The share check of a start (`vmShares`) for a lifecycle operation that reopens a machine's shares: the message
    /// for the agent when it is refused, else nil. The one place the control handlers decide it.
    private func vmControlShareRefusal(_ inputs: VMShareInputs, sessionID sid: SessionID) -> String? {
        vmShares(inputs, sessionID: sid).refusal
    }

    /// How long `restart` waits for a Linux guest's `sync` before it stops the machine anyway.
    static let restartSyncTimeoutNanos: UInt64 = 30_000_000_000

    /// `restart` after the share check passed: stop the machine (its running state is lost by a restart anyway; engine
    /// `stop` also deletes a saved state of a suspended one) instead of letting the engine boot the list stored at its
    /// last start; the next tool call builds a fresh spec, checks it and boots it. Its disk is kept. No path in the reply.
    ///
    /// The manager's stop cuts power at once, and the manager offers no clean shutdown other than its `restart(name:)`
    /// (which reboots the stored list). A Linux guest's root file system can then need recovery at the next boot (the
    /// engine's own restart synced and powered off first for that reason), so when `syncFirst` is set and the guest is
    /// live and not paused, its buffers are flushed first with `/bin/sync`, through the command path the tools use
    /// (`manager.run`), bounded by ``restartSyncTimeoutNanos`` (the channel's connect is bounded by the engine as
    /// well). A guest that does not answer, or a sync that fails or times out, only costs that wait: the stop follows.
    private func vmControlStoppedInstead(
        vmName: String, label: String, manager: MacVMManager, syncFirst: Bool
    ) async -> MCPApprovalServer.VMControlReply {
        let line = beginLifecycleTransition(
            "Shutting down the \(label) VM…", settled: "Shut down the \(label) VM.", icon: "power")
        if syncFirst, await manager.isRunning(name: vmName), await !manager.isPaused(name: vmName) {
            _ = try? await manager.run(
                name: vmName, command: "/bin/sync", workdir: nil, timeoutNanos: Self.restartSyncTimeoutNanos,
                asBackgroundWork: false)
        }
        await manager.stop(name: vmName)
        finishActivity(line, "Shut down the \(label) VM.")
        return .ok(
            state: "stopped",
            message: "Stopped the \(label) VM for the restart (its running state is gone, its disk is kept): the next "
                + "command boots it with this chat's current shared folders.")
    }

    /// The check that precedes every restart of an existing scratch container from the app (section 3.8, steps 1 to 6):
    /// the `exec` operation and the monitor's `container:` start both call it directly before their `ensureRunning`.
    /// The selection is made again from app records (the parent's spec, the recorded project root, the trust snapshot)
    /// and must equal the stored spec's mounts, then each root and the worktree must still resolve to themselves.
    /// Returns nil when the start may go ahead; otherwise logs the refusal (LOG10) and returns the message for the agent
    /// (M9, no path). The caller does not start the container.
    private func scratchStartRefusalMessage(
        for spec: ContainerSpec, sessionID sid: SessionID, hostWorktree: String,
        parentSpec: ContainerSpec?, recordedProjectRoot: String?
    ) -> String? {
        let refusal: ScratchContainerMounts.Refusal?
        switch ScratchContainerMounts.select(
            worktree: hostWorktree, parent: parentSpec,
            recordedProjectRoot: recordedProjectRoot, trust: HostGitTrust.current)
        {
        case .failure(let selectionRefusal):
            refusal = selectionRefusal
        case .success(let selected) where selected != spec.mounts:
            refusal = .rootMoved
        case .success:
            refusal = ScratchContainerMounts.verifyAtMountTime(spec.mounts, worktree: hostWorktree)
        }
        guard let refusal else { return nil }
        HostGitNotices.log(
            "hostgit.mount.refused session=\(sid.short) reason=\(refusal.rawValue)", dedupeKey: nil)
        return ScratchContainerMounts.agentMessage(refusal)
    }

    /// Handle a `linux_container` call: the agent manages its own throwaway Linux containers. Every
    /// operation is authorized by ownership rather than a host-style approval: names are resolved only
    /// through this backend session's private `agentContainerSpecs` map, so the agent cannot address a
    /// host resource, its enclosing sandbox, or another session's container. Containers run under a
    /// session-scoped `nucleic-scr-<short>-…` name; the idle timer stops them and launch-time disk GC
    /// reaps their clones, so a forgotten container costs nothing durable.
    func handleLinuxContainerCall(
        _ call: MCPApprovalServer.ContainerToolCall, defaultImage: String, hostWorktree: String,
        parentSpec: ContainerSpec?, recordedProjectRoot: String?
    ) async -> MCPApprovalServer.ContainerToolReply {
        guard let manager = containerManager else {
            return .denied(message: "Agent-managed containers are not available.")
        }
        guard let sid = sessionID else {
            return .denied(message: "No active session for containers.")
        }
        let op = call.op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // The manager outlives provider/backend reconstruction and retains the exact specs that
        // THIS session materialized. Merge them before every operation so a resumed turn neither
        // loses `list` visibility nor rejects a safe, session-owned `exec` after its backend changed.
        for spec in await manager.agentContainerSpecs(for: sid) {
            if agentContainerSpecs[spec.name] == nil { agentContainerSpecs[spec.name] = spec }
        }

        // The map is the ownership boundary. Even a guessed physical name is rejected unless this
        // session created it, which makes create/exec/stop/remove safe without host approval.
        if op == "list" {
            let names = agentContainerSpecs.keys.sorted()
            return .ok(
                name: "", names: names,
                message: names.isEmpty
                    ? "You have not created any containers this session."
                    : "\(names.count) container(s).")
        }
        guard ["create", "exec", "stop", "remove"].contains(op) else {
            return .denied(
                message: "Unknown op '\(call.op)'. Use create, exec, stop, remove, or list.")
        }
        switch op {
        case "create":
            let logical = agentContainerName(for: sid, label: call.name)
            if agentContainerSpecs[logical] != nil {
                return .denied(
                    message: "A container named \(logical) already exists — exec into it, or remove "
                        + "it first.")
            }
            let image = call.image.flatMap { $0.isEmpty ? nil : $0 } ?? defaultImage
            // Narrate the (possibly slow — an image pull can take a while) create so it reads in chat
            // the way "Booting the … VM…" does for a cold VM start; the settled reply the agent reads
            // still carries the container's name.
            let line = beginLifecycleTransition(
                "Creating the Linux container from \(image)…",
                settled: "Created the Linux container from \(image).", icon: "shippingbox")
            // The scratch container gets no host path that is not a mount root of its parent
            // session container, and only the roots that cover the worktree and the project's
            // `.git` (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.8). Each root
            // is a mount point inside the parent, which the agent cannot rename from there, so no
            // file or link the agent wrote (a `.git` pointer, a `commondir`) chooses a mount
            // source. The roots are mounted at their own host paths, so the worktree's absolute
            // git pointers resolve inside the guest.
            let mounts: [ContainerSpec.Mount]
            switch ScratchContainerMounts.select(
                worktree: hostWorktree, parent: parentSpec,
                recordedProjectRoot: recordedProjectRoot, trust: HostGitTrust.current)
            {
            case .success(let selected):
                mounts = selected
            case .failure(let refusal):
                HostGitNotices.log(
                    "hostgit.mount.refused session=\(sid.short) reason=\(refusal.rawValue)",
                    dedupeKey: nil)
                let message = ScratchContainerMounts.agentMessage(refusal)
                finishActivity(line, message, icon: "exclamationmark.triangle")
                return .denied(message: message)
            }
            // A host-run session normally serves MCP over loopback TCP, which an isolated scratch
            // container cannot reach. Lazily add a sibling unix listener and relay that into the
            // default hydrangeaOS image, just as a containerized parent session does. Observation stays
            // best-effort: failure to add this auxiliary listener must never prevent container use.
            if image == ProjectSandbox.defaultImage, hostShellSocketPath == nil,
                let server = runServer
            {
                let path = ApprovalServerRegistry.controlSocketPath(
                    for: "scratch-\(sid.short.lowercased())\(ContainerManager.channelSuffix)")
                if (try? await server.start(unixSocketPath: path)) != nil {
                    hostShellSocketPath = path
                }
            }
            let spec = ContainerSpec(
                name: logical,
                image: image,
                mounts: mounts,
                // H3 round 6d (forced by the mount check): a per-session parent's project mounts are now spelled as
                // `realpath` spells them. Round 6e (forced by the mount change, review C-12): `select` places each mount
                // where the parent placed it inside its container (the canonical spelling), so the working directory is
                // spelled inside that place (`ScratchContainerMounts.guestPath(_:inside:trust:)`); `select` has just
                // found a mount that covers it.
                workdir: ScratchContainerMounts.guestPath(hostWorktree, inside: mounts, trust: HostGitTrust.current)
                    ?? hostWorktree,
                env: [:],
                idleTimeout: TimeInterval(ProjectSandbox.defaultIdleTimeoutSeconds),
                agentHomeStaging: "",
                agentHomeWritable: "",
                role: .scratchContainer,
                // Default hydrangeaOS scratch containers can reuse the session's live control socket.
                // Custom images keep their existing no-control-plane degradation behavior.
                relayedSockets: (image == ProjectSandbox.defaultImage ? hostShellSocketPath : nil)
                    .map { [.control(hostPath: $0)] } ?? [])
            // Section 3.8 step 6, immediately before the engine shares the roots: each selected
            // root and the worktree still resolve to themselves.
            if let refusal = ScratchContainerMounts.verifyAtMountTime(mounts, worktree: hostWorktree) {
                HostGitNotices.log(
                    "hostgit.mount.refused session=\(sid.short) reason=\(refusal.rawValue)",
                    dedupeKey: nil)
                let message = ScratchContainerMounts.agentMessage(refusal)
                finishActivity(line, message, icon: "exclamationmark.triangle")
                return .denied(message: message)
            }
            HostGitNotices.log(
                "hostgit.mount.ok session=\(sid.short) roots=\(mounts.count)", dedupeKey: nil)
            do {
                _ = try await manager.ensureRunning(spec)
                await manager.finished(name: logical)  // arm the idle timer; the agent execs later
                agentContainerSpecs[logical] = spec
                finishActivity(line, "Created the Linux container \(logical) from \(image).")
                return .ok(
                    name: logical, names: agentContainerSpecs.keys.sorted(),
                    message: "Created container \(logical) from \(image).")
            } catch {
                finishActivity(
                    line, "Couldn't create the Linux container from \(image).",
                    icon: "exclamationmark.triangle")
                return .denied(message: "Container error: \(String(describing: error))")
            }

        case "exec":
            guard let logical = call.name.flatMap({ $0.isEmpty ? nil : $0 }),
                let spec = agentContainerSpecs[logical]
            else {
                return .denied(
                    message: "Unknown container. Create one first, or check `list` for the name.")
            }
            guard let command = call.command.flatMap({ $0.isEmpty ? nil : $0 }) else {
                return .denied(message: "Provide a `command` to exec.")
            }
            let timeoutNanos: UInt64
            if let timeoutMs = call.timeoutMs {
                guard (Self.containerCommandMinTimeoutMillis...Self.containerCommandMaxTimeoutMillis)
                    .contains(timeoutMs)
                else {
                    return .denied(
                        message: "timeout_ms must be between "
                            + "\(Self.containerCommandMinTimeoutMillis) and "
                            + "\(Self.containerCommandMaxTimeoutMillis).")
                }
                timeoutNanos = UInt64(timeoutMs) * 1_000_000
            } else {
                timeoutNanos = configuration.containerCommandTimeoutNanos
            }
            if let route = leasedContainerExec {
                // Another device lends the workspace (C5 P10): the command runs there, on the
                // session's checkout, and its write-back is fenced before the exit comes back.
                do {
                    if let leased = try await route(LeasedContainerExec(
                        session: sid, logicalName: logical, spec: spec,
                        workdir: call.workdir ?? spec.workdir,
                        argv: CommandInterceptor.agentShellArgv(command)))
                    {
                        return await runContainerExec(
                            leased, command: command, containerName: logical, manager: nil,
                            timeoutNanos: timeoutNanos)
                    }
                } catch {
                    return .denied(message: "Leased workspace error: \(String(describing: error))")
                }
            }
            var startLine: ActivityLine?
            do {
                // Narrate a cold restart — an idle-stopped container has to be started again before
                // the command runs — the way "Booting the … VM…" does for a VM exec. A warm reuse is
                // instant and needs no note. Not `narratesTool`: unlike the lifecycle ops, an `exec`
                // keeps its tool card (it shows the command + output), so this line sits alongside
                // it rather than replacing it.
                if await !manager.isRunning(name: logical) {
                    startLine = beginActivity(
                        "Starting the Linux container \(logical)…",
                        settled: "Started the Linux container \(logical).", icon: "hourglass")
                }
                // Every start is preceded by the check of the first start (section 3.8, steps 1 to 6):
                // between a stop and this restart the agent can have replaced the worktree or a root by
                // a link, which the stored mounts would follow. The selection is made again from app
                // records and must equal the stored mounts, then each still resolves to itself.
                // Not gated on `isRunning`: a `stop` call or the idle timer can land between that await
                // and the start, and only the manager knows whether the call below starts the box.
                // The check is `scratchStartRefusalMessage`, which the monitor's start calls as well.
                if let message = scratchStartRefusalMessage(
                    for: spec, sessionID: sid, hostWorktree: hostWorktree, parentSpec: parentSpec,
                    recordedProjectRoot: recordedProjectRoot)
                {
                    finishActivity(startLine, message, icon: "exclamationmark.triangle")
                    return .denied(message: message)
                }
                _ = try await manager.ensureRunning(spec)  // restart it if it idle-stopped
                finishActivity(startLine, "Started the Linux container \(logical).")
                startLine = nil
                defer { Task { await manager.finished(name: logical) } }
                var env: [String: String] = [:]
                if spec.controlSocketHostPath != nil, let server = runServer,
                    let token = serverToken
                {
                    await server.registerShellReport(token: token) { [weak self] calls in
                        Task { await self?.handleShellReport(calls) }
                    }
                    env = CommandInterceptor.hookEnv(
                        host: "127.0.0.1", port: WorkspaceGuestContract.nucleicControl.bridgePort,
                        token: token, sessionID: sid, commandTracing: false,
                        environment: .container(name: logical))
                }
                let handle = try await manager.exec(
                    name: logical, workdir: call.workdir ?? spec.workdir, env: env,
                    argv: CommandInterceptor.agentShellArgv(command))
                return await runContainerExec(
                    handle, command: command, containerName: logical, manager: manager,
                    timeoutNanos: timeoutNanos)
            } catch {
                finishActivity(
                    startLine, "Couldn't start the Linux container \(logical).",
                    icon: "exclamationmark.triangle")
                return .denied(message: "Container error: \(String(describing: error))")
            }

        case "stop":
            guard let logical = call.name.flatMap({ $0.isEmpty ? nil : $0 }),
                agentContainerSpecs[logical] != nil
            else {
                return .denied(message: "Unknown container. Check `list` for the name.")
            }
            let line = beginLifecycleTransition(
                "Stopping the Linux container \(logical)…",
                settled: "Stopped the Linux container \(logical).", icon: "stop.circle")
            await manager.stopAgentContainer(name: logical)
            finishActivity(line, "Stopped the Linux container \(logical).")
            return .ok(
                name: logical, names: agentContainerSpecs.keys.sorted(),
                message: "Stopped \(logical) (its disk is kept; exec restarts it).")

        default:  // "remove"
            guard let logical = call.name.flatMap({ $0.isEmpty ? nil : $0 }),
                agentContainerSpecs[logical] != nil
            else {
                return .denied(message: "Unknown container. Check `list` for the name.")
            }
            let line = beginLifecycleTransition(
                "Removing the Linux container \(logical)…",
                settled: "Removed the Linux container \(logical).", icon: "trash")
            let removed = await manager.removeAgentContainer(name: logical)
            finishActivity(line, "Removed the Linux container \(logical).")
            agentContainerSpecs[logical] = nil
            return .ok(
                name: logical, names: agentContainerSpecs.keys.sorted(),
                message: removed ? "Removed \(logical)." : "Removed \(logical) (was not running).")
        }
    }

    /// Run one scratch-container command under the same lifecycle controls as `host_exec`: tracked
    /// for Stop/shutdown, watched for a genuine output+resource stall, and hard-bounded by the
    /// per-call execution deadline. Container handles signal their guest process group directly.
    private func runContainerExec(
        _ handle: any ProcessHandle,
        command: String,
        containerName: String,
        manager: ContainerManager?,
        timeoutNanos: UInt64
    ) async -> MCPApprovalServer.ContainerToolReply {
        containerCommandSeq += 1
        let commandID = containerCommandSeq
        inFlightContainerHandles[commandID] = handle
        defer { inFlightContainerHandles[commandID] = nil }

        let stallID = UUID().uuidString
        let label = Self.hostCommandLabel(command)
        let resourceSampler: @Sendable () async -> ProcessResourceActivity? = {
            // A leased command runs on another device: only its output can show it is alive.
            guard let manager, let sample = await manager.sampleResourceUsage(name: containerName)
            else {
                return nil
            }
            return ProcessResourceActivity(
                cpuFraction: sample.cpuPercent / 100.0, ioBytes: sample.ioBytes)
        }
        let stallMonitor = ProcessStallMonitor(
            handle: handle,
            config: configuration.processStallConfig,
            resourceSampler: resourceSampler,
            outputIdleCounts: !Self.terminalStageBuffersOutput(command),
            onStall: { [weak self] idleSeconds in
                await self?.reportContainerStall(
                    stallID: stallID, label: label, handle: handle, idleSeconds: idleSeconds)
            },
            onResolve: { [weak self] resolution in
                await self?.resolveContainerStallInternal(
                    stallID: stallID, resolution: resolution.rawValue)
            })
        stallMonitor.start()
        defer {
            stallMonitor.cancel()
            resolveContainerStallInternal(
                stallID: stallID, resolution: StallResolution.exited.rawValue)
            killedContainerStalls.removeValue(forKey: stallID)
        }

        // Drain both streams concurrently and cap them like host_exec. Besides avoiding pipe
        // deadlock, the cap prevents a noisy build from growing the backend indefinitely.
        async let out = Self.collect(handle.stdoutLines)
        async let err = Self.collect(handle.stderrLines)

        guard await handle.waitForExit(within: max(1, timeoutNanos)) else {
            await handle.terminate()
            let (stdout, stderr) = await (out, err)
            let seconds = max(1, timeoutNanos / 1_000_000_000)
            let note = "… Linux container command exceeded its \(seconds)s execution timeout and "
                + "was terminated (its guest process group was killed). Re-run with a narrower "
                + "scope or a larger timeout_ms if it legitimately needs longer."
            return .ran(
                exitCode: -1, stdout: stdout,
                stderr: stderr.isEmpty ? note : stderr + "\n" + note)
        }

        let completion = await WorkspaceCommandCompletion.wait(for: handle)
        let code = completion.exitCode
        let (stdout, childStderr) = await (out, err)
        let completionNote = NucleicWorkspaceExec.completionNote(completion.note)
        let stderr = completionNote.map { childStderr.isEmpty ? $0 : childStderr + "\n" + $0 } ?? childStderr
        if let source = killedContainerStalls.removeValue(forKey: stallID) {
            let note = Self.stallKillResultNote(
                location: "Linux container", processScope: "guest process group", source: source)
            return .ran(
                exitCode: code, stdout: stdout,
                stderr: stderr.isEmpty ? note : stderr + "\n" + note)
        }
        return .ran(exitCode: code, stdout: stdout, stderr: stderr)
    }

    /// A session-scoped logical name for an agent-created container. `label` (if given) is sanitized to
    /// `[a-z0-9-]`; otherwise a `scratch-N` name is generated. Carries the build-channel suffix so
    /// launch-time disk GC (`ContainerManager.ownsContainer`) reaps only this channel's clones.
    ///
    /// The session-scoped prefix is `ContainerManager`'s, because the manager reads it back: a chat in
    /// a background wait has its scratch boxes pinned alive by that same prefix test, so the two must
    /// not drift.
    private func agentContainerName(for sid: SessionID, label: String?) -> String {
        let base = String(ContainerManager.agentContainerPrefix(for: sid).dropLast())  // no trailing "-"
        let suffix = ContainerManager.channelSuffix
        if let label, !label.isEmpty {
            let cleaned = label.lowercased().map { $0.isLetter || $0.isNumber ? $0 : Character("-") }
            let safe = String(cleaned.prefix(24))
            let trimmed = safe.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            if !trimmed.isEmpty { return "\(base)-\(trimmed)\(suffix)" }
        }
        var n = 1
        while agentContainerSpecs["\(base)-scratch\(n)\(suffix)"] != nil { n += 1 }
        return "\(base)-scratch\(n)\(suffix)"
    }

    /// How the user answered a host-command conflict prompt (HOST_EXEC §concurrency).
    private enum HostConflictResolution {
        /// "Run anyway" — a false positive; override the detector and claim the slot now.
        case runAnyway
        /// "Wait" — join the FIFO queue and run once the conflicting command finishes.
        case wait
        /// "Cancel" — don't run; the agent is told to wait-and-retry itself.
        case skip
    }

    /// After the user chooses **Wait** on a host-command conflict (HOST_EXEC §concurrency): join the
    /// FIFO wait queue and poll until this session reaches the head and no similar command is still
    /// running, then run on the host and release the slot. Returns the host reply once it runs, or
    /// `nil` if the run was interrupted (Stop) before the slot freed — the caller turns that into a
    /// cancellation result. The queue keeps our place across polls, so waiters proceed in the order
    /// they chose Wait.
    ///
    /// Narrates the wait into the transcript so a parked run doesn't read as a hang: one muted note
    /// when we start waiting (naming the conflicting session), and another when the slot frees and the
    /// command actually starts. Mirrors the lock-event notes.
    private func waitForHostCommandSlot(
        sessionID sid: SessionID, command: String, workdir: String, shell: String? = nil,
        conflicts: [HostCommandConflict], coordinator: ConflictCoordinator
    ) async -> MCPApprovalServer.HostExecReply? {
        await coordinator.enqueueHostCommandWait(sessionID: sid, command: command)
        let names = Self.conflictSessionNames(conflicts)
        let waited = "Waited for \(names) to finish a similar host command"
        let line = beginActivity(
            "Waiting for \(names) to finish a similar host command, then running: "
                + Self.oneLine(command),
            settled: "\(waited).", icon: "hourglass")
        while true {
            // Bail the moment the user stops the run — don't leave a phantom in the queue.
            if interruptRequested {
                await coordinator.dequeueHostCommandWait(sessionID: sid)
                finishActivity(line, "Stopped waiting for \(names) to finish a similar host command.")
                return nil
            }
            switch await coordinator.claimQueuedHostCommand(sessionID: sid, command: command) {
            case .clear:
                finishActivity(
                    line, "\(waited), then started: \(Self.oneLine(command))", icon: "play.fill")
                let reply = await runOnHost(command: command, workdir: workdir, shell: shell)
                await coordinator.endHostCommand(sessionID: sid)
                return reply
            case .conflict:
                // Still blocked — the twin is running (or an earlier waiter is ahead). Sleep, then
                // re-poll; the wait queue holds our FIFO place across the gap. A cancelled sleep
                // (Task teardown) just loops back to the interrupt check above.
                try? await Task.sleep(nanoseconds: Self.hostCommandWaitPollInterval)
            }
        }
    }

    /// How often a queued host command re-checks whether its slot has freed (HOST_EXEC §concurrency).
    /// One second trades negligible latency for a near-idle poll — a build the waiter is parked behind
    /// runs for far longer than this.
    private static let hostCommandWaitPollInterval: UInt64 = 1_000_000_000

    /// Surface the in-chat override prompt when a host command would collide with a *similar* command
    /// already running in another session (HOST_EXEC §concurrency). The approval carries a
    /// `host_command_conflict` payload (which session, its command, why) that the GUI renders as a
    /// dedicated card with **Run anyway** / **Wait** / **Cancel**. Deliberately one-shot — a false
    /// positive now isn't remembered, so the next overlap is re-evaluated on its own merits. "Wait"
    /// and "Run anyway" both arrive as non-deny `.allow`; they're told apart by the
    /// `HostCommandConflictSignal.waitInputKey` flag the Wait button sets in `updatedInput`.
    private func surfaceHostCommandConflict(command: String, conflicts: [HostCommandConflict]) async
        -> HostConflictResolution
    {
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: MCPApprovalServer.qualifiedHostExecToolName,
            input: .object([
                "command": .string(command),
                "host_command_conflict": .object([
                    "with": .array(conflicts.map { c in
                        .object([
                            "session": .string(c.sessionTitle),
                            "command": .string(c.command),
                            "reason": .string(c.reason),
                        ])
                    })
                ]),
            ]),
            title: "Possible conflict with \(Self.conflictSessionNames(conflicts)): "
                + "a similar host command is already running",
            risk: .hostExec,
            createdAt: configuration.now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .allow(let updatedInput):
            // "Wait" and "Run anyway" both come back as `.allow`; the Wait button flags itself in
            // `updatedInput`, so a present-and-true flag means queue, otherwise override now.
            if updatedInput?[HostCommandConflictSignal.waitInputKey]?.boolValue == true {
                return .wait
            }
            return .runAnyway
        case .allowAlways:
            return .runAnyway  // a blanket allow → override the detector
        case .deny:
            return .skip
        case .cancelRun:
            interruptRequested = true
            await cancelRun()
            return .skip
        }
    }

    /// Name the conflicting session(s) for the prompt title / denial message: "session 'A'",
    /// "sessions 'A' and 'B'", or "sessions 'A', 'B', and 1 more".
    private static func conflictSessionNames(_ conflicts: [HostCommandConflict]) -> String {
        let titles = conflicts.map { "'\($0.sessionTitle)'" }
        switch titles.count {
        case 0: return "another session"
        case 1: return "session \(titles[0])"
        case 2: return "sessions \(titles[0]) and \(titles[1])"
        default:
            return "sessions \(titles.prefix(2).joined(separator: ", ")), and \(titles.count - 2) more"
        }
    }

    /// The tool-result text when the user skips a conflicting host command: name the session(s) and
    /// frame it as "wait and retry," not a hard failure, so the agent coordinates rather than gives up.
    private static func hostConflictDenial(_ conflicts: [HostCommandConflict]) -> String {
        let detail = conflicts.first.map { " (\($0.sessionTitle) is running `\(oneLine($0.command))`)" } ?? ""
        return "Not run: a similar host command is already in progress in "
            + "\(conflictSessionNames(conflicts))\(detail). To avoid two host commands colliding "
            + "(e.g. simultaneous builds sharing the host, or a shared trunk's build directory), the "
            + "user chose not to run both at once. Wait for the other to finish and retry, or run a "
            + "non-overlapping command."
    }

    /// Run `command` on the host shell in the session's worktree, capturing stdout/stderr (each
    /// capped) and the exit code. Runs OUTSIDE the container — this is the deliberate sandbox
    /// escape, reached only after explicit approval. The shell is `hostShellArgv`'s pick
    /// (docs/HYDRASHELL.md §7.7.6): bundled hydrashell `-c` when `nucleic.host.shell` = hydrashell, else the
    /// historical `/bin/zsh -lc`; `shell: "zsh"` is the per-call escape hatch.
    private func runOnHost(command: String, workdir: String, shell: String? = nil) async
        -> MCPApprovalServer.HostExecReply
    {
        // Pin the git/gh the agent runs on the host (`git push`, `gh pr create`, a signed `git
        // commit`, …) to the app's Managed Git credential — the same hermetic env Nucleic's own
        // host-side git uses (`provisionHost`: GIT_SSH_COMMAND on the configured key, IdentitiesOnly /
        // IdentityAgent=none / -F /dev/null, plus the SSH-signing config). Without it, the login shell
        // below inherits the user's ssh-agent and `~/.ssh` (e.g. 1Password), so the agent's push
        // authenticates with the user's *personal* key — never the Managed Git key — and prompts for
        // authorization. GIT_SSH_COMMAND pins git's ssh to the Managed Git key for *every* remote, not
        // just github.com; it governs only git, so a standalone `ssh somehost` the agent runs is
        // unaffected. No-op when no Managed Git credential is configured. GH_CONFIG_DIR is dropped: it
        // carries only `git_protocol: ssh` (no gh auth), and forcing it would break gh's *API* auth when
        // no token is set (gh resolves auth from GH_TOKEN or the host gh login instead); SSH is pinned.
        // The agent's own host command: the session is the explicit context, so the delivery is
        // reported to the trace (C3 A6; label and consumer only, never the key).
        let (gitEnv, gitCleanup) = GitHubCredentialProvisioner.provisionHost(session: sessionID)
        defer { gitCleanup() }
        var env = gitEnv
        env.removeValue(forKey: "GH_CONFIG_DIR")
        let argv = CommandInterceptor.hostShellArgv(command, forceZsh: shell == "zsh")
        // hydrashell on the host (docs/HYDRASHELL.md §7.7): wire its observation at this run's own control
        // endpoint so host_exec exec events reach the feed — direct loopback POST on a host run
        // (§6.2's simplest surface), or the run's control socket host path on a containerized run.
        // Capture defaults to `meta` (§7.7.4: the host filesystem is the user's). Skipped entirely
        // on the zsh path, where the env would be inert anyway.
        if argv[0] != "/bin/zsh", let sid = sessionID {
            if let endpoint = hostControlEndpoint {
                env.merge(
                    CommandInterceptor.hookEnv(
                        host: endpoint.host, port: endpoint.port, token: endpoint.token,
                        sessionID: sid, commandTracing: false,
                        shellCapture: HostShellSettings.shellCapture, environment: .host)
                ) { _, new in new }
            } else if let socket = hostShellSocketPath, let token = serverToken {
                env["NUCLEIC_SHELL_SOCKET"] = socket
                env["NUCLEIC_HOOK_TOKEN"] = token
                env["NUCLEIC_SESSION_ID"] = sid.rawValue
                env["NUCLEIC_SHELL_CAPTURE"] = HostShellSettings.shellCapture
                env["NUCLEIC_SHELL_ENVIRONMENT_KIND"] = HydrashellEnvironment.host.kind.rawValue
                env["NUCLEIC_SHELL_ENVIRONMENT_ID"] = HydrashellEnvironment.host.id
                env["NUCLEIC_SHELL_ENVIRONMENT_LABEL"] = HydrashellEnvironment.host.label
            }
        }
        let spec = ProcessSpec(
            executable: argv[0],
            args: Array(argv.dropFirst()),
            cwd: workdir,
            env: env,
            stdinMode: .closed,
            // No Nucleic subprocess may use a credential Nucleic didn't mediate. Strip any ambient
            // Claude/Codex API key the app happened to inherit so it can't reach a host command
            // (the login shell may still re-export one from the user's own dotfiles — that's the
            // user's host, outside Nucleic's control).
            removeFromEnvironment: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "CODEX_API_KEY"])
        do {
            let handle = try await processHost.launch(spec)
            // Track it so Stop / session teardown can reap this command (and its process tree).
            hostCommandSeq += 1
            let commandID = hostCommandSeq
            inFlightHostHandles[commandID] = handle
            defer { inFlightHostHandles[commandID] = nil }

            // Watch for a hang: if this command goes silent with near-zero CPU, raise an in-transcript
            // alert with a Kill button (``reportHostStall``) so the user isn't stuck waiting out the
            // 30-minute wall-clock timeout below. The monitor never touches the process — it only
            // observes and reports; the Kill button (``resolveProcessStall``) does the tree-kill. The
            // one exception is an unattended Orchestra run, where `reportHostStall` reaps the tree
            // itself because there is no user in front of that transcript to press the button.
            let stallID = UUID().uuidString
            let stallLabel = Self.hostCommandLabel(command)
            let cpuSampler: (@Sendable () -> UInt64)?
            let ioSampler: (@Sendable () -> UInt64)?
            if handle.supportsHostCPUSampling {
                let pid = handle.processID
                cpuSampler = { hostProcessTreeCPUNanos(of: pid) }
                ioSampler = { hostProcessTreeIOBytes(of: pid) }
            } else {
                cpuSampler = nil
                ioSampler = nil
            }
            // When the pipeline's terminal stage is a non-follow `tail`/`head`, it buffers its whole
            // input until EOF, so the captured stdout is silent by construction — "no output" is then
            // a meaningless liveness signal, and the stall verdict must rest on CPU/I/O alone.
            let outputIdleCounts = !Self.terminalStageBuffersOutput(command)
            let stallMonitor = ProcessStallMonitor(
                handle: handle,
                config: configuration.processStallConfig,
                cpuSampler: cpuSampler,
                ioSampler: ioSampler,
                outputIdleCounts: outputIdleCounts,
                onStall: { [weak self] idleSeconds in
                    await self?.reportHostStall(
                        stallID: stallID, label: stallLabel, handle: handle, idleSeconds: idleSeconds)
                },
                onResolve: { [weak self] resolution in
                    await self?.resolveHostStallInternal(stallID: stallID, resolution: resolution.rawValue)
                })
            stallMonitor.start()
            // Cancelling the monitor here races its own exit watcher, and whichever lands first
            // suppresses the other — so a command that exits at the same moment this call returns
            // can lose its `.exited` resolution. Close the alert out directly as well: the
            // resolution is idempotent (it no-ops unless an alert is actually live), and an alert
            // that never closes would leave its popup pinned over the composer.
            defer {
                stallMonitor.cancel()
                resolveHostStallInternal(
                    stallID: stallID, resolution: StallResolution.exited.rawValue)
                // Runs after the return value is built, so the hang-kill note below still sees its
                // entry; this only keeps the set from growing on the paths that don't drain it.
                killedHostStalls.removeValue(forKey: stallID)
            }

            // Drain both pipes concurrently so a full stderr buffer can't deadlock stdout.
            async let out = Self.collect(handle.stdoutLines)
            async let err = Self.collect(handle.stderrLines)

            // Bound the wait: a hung host command (a deadlocked `swift test`, a wedged build) must not
            // wedge the tool call forever — the MCP tool timeouts are pinned effectively infinite for
            // human-in-the-loop calls, so nothing else caps this. On timeout, reap the WHOLE process
            // tree (the login shell forks make/swift/xctest/…; killing just the shell orphans them and
            // they keep the shared trunk's `.build` lock) and hand the agent a real result.
            //
            // But the wall clock alone is NOT evidence of a hang, and a long build that is still
            // compiling must be allowed to finish. So the ceiling only reaps a command that `stallMonitor`
            // has independently confirmed wedged — output-silent AND under both the CPU and disk-I/O
            // thresholds, sustained. A command that is merely slow gets another window, re-checked on the
            // same terms, for as long as it keeps doing work; the user still sees the stall alert (with
            // its Kill button) and Stop, which are the interactive ways out. On an unattended Orchestra
            // run the alert has already done the reaping, so this ceiling is only ever the backstop for
            // a command whose stall was never confirmed.
            let timeout = configuration.hostCommandTimeoutNanos
            var waited: UInt64 = 0
            var window = timeout
            while !(await handle.waitForExit(within: window)) {
                waited &+= window
                // Past the ceiling, re-examine on a shorter cadence rather than granting another full
                // ceiling — a command that wedges just after the 30m mark shouldn't hold the tool call
                // for another 30. Each pass leaves one background waiter parked on `wait()` (harmless,
                // and it resolves on exit), so the cadence is minutes, not seconds; the user already
                // gets the interactive stall alert within ~6m of real silence either way.
                window = Self.hostStallRecheckNanos
                guard stallMonitor.isStalled else { continue }  // still working — let it run
                await handle.terminateTree()
                let (stdout, stderr) = await (out, err)
                let minutes = waited / 1_000_000_000 / 60
                let note = "… host command ran \(minutes)m and then went idle — no output and "
                    + "near-zero CPU and disk I/O — so it was treated as wedged and terminated (its "
                    + "process tree was killed). Re-run with a narrower scope, or increase the host "
                    + "command timeout if it legitimately needs longer."
                return .ran(
                    exitCode: -1, stdout: stdout,
                    stderr: stderr.isEmpty ? note : stderr + "\n" + note)
            }
            let code = await handle.wait()
            let (stdout, stderr) = await (out, err)
            // If hang detection reaped this command, say so in the tool result. This includes the
            // interactive Kill button as well as unattended Orchestra policy; in both cases a bare
            // signal exit hides the cause from the agent and invites a blind retry.
            if let source = killedHostStalls.removeValue(forKey: stallID) {
                let note = Self.stallKillResultNote(
                    location: "Host", processScope: "entire process tree", source: source)
                return .ran(
                    exitCode: code, stdout: stdout,
                    stderr: stderr.isEmpty ? note : stderr + "\n" + note)
            }
            return .ran(exitCode: code, stdout: stdout, stderr: stderr)
        } catch {
            return .ran(
                exitCode: -1, stdout: "",
                stderr: "Failed to launch host command: \(error)")
        }
    }

    /// A short, human-friendly label for a host command line — the first meaningful token(s), so the
    /// stall alert reads "…“swift test”…" rather than the whole `zsh -lc` script. Best-effort.
    static func hostCommandLabel(_ command: String) -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        // Take the first line, then cap length so a giant one-liner doesn't blow out the note.
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmed
        return firstLine.count > 60 ? String(firstLine.prefix(60)) + "…" : firstLine
    }

    /// Agent-facing explanation appended to stderr when the hang detector causes termination. Keep
    /// this richer than the transcript's short resolution note: the agent needs to know the call
    /// failed, that any captured output is partial, and that an unchanged retry is the wrong next
    /// move. Shared by host and scratch-container commands so the policy cannot drift by executor.
    private static func stallKillResultNote(
        location: String, processScope: String, source: StallKillSource
    ) -> String {
        let actor = source == .user
            ? "the user pressed the hang alert's Kill button"
            : "no user was watching this Orchestra run, so Nucleic killed it automatically"
        return "… \(location) command was likely hung after prolonged output and resource "
            + "inactivity; \(actor), and its \(processScope) was terminated. Treat this tool call "
            + "as failed and do not automatically retry the same command. Any stdout/stderr above "
            + "is partial. Diagnose a stuck child, lock, prompt, or buffering pipeline first; then "
            + "narrow the command or retry only with a materially different approach that reports "
            + "progress."
    }

    /// Whether the pipeline's *terminal* stage withholds its output until upstream EOF — a non-follow
    /// `tail`, which can't know its "last N" lines until the stream ends and so buffers everything
    /// until then. When it does, the captured stdout stays silent for the whole run no matter how
    /// alive the command is, so ``ProcessStallMonitor`` must not count "no output" against it (agents
    /// routinely wrap a long, quiet command in `| tail -6` for token thrift, which otherwise reads as
    /// a hang). A following `tail -f`/`-F` streams and is *not* buffering; and `head`, which emits its
    /// first N lines as they arrive, streams too — so only non-follow `tail` qualifies. Uses the same
    /// parsed, ordered ``HostCommandSummary`` invocations the approval UI relies on, so it sees the
    /// real last program of the pipeline.
    static func terminalStageBuffersOutput(_ command: String) -> Bool {
        guard let last = HostCommandSummary.summary(for: command)?.invocations.last,
            last.program == "tail"
        else { return false }
        // `-f`/`-F`/`--follow`/`--retry` make tail stream; anything else buffers to EOF.
        return !last.flags.contains { flag in
            let name = flag.name.drop(while: { $0 == "-" })
            if flag.name.hasPrefix("--") {
                return name == "follow" || name == "retry"
            }
            // A short flag (possibly bundled, e.g. `-fn`) that includes `f`/`F` is a follow.
            return name.contains("f") || name.contains("F")
        }
    }

    /// The stall monitor observed this host command go silent + idle-CPU: raise the in-transcript
    /// alert (a distinct note the UI renders with a Kill button) and remember the handle so the Kill
    /// button can find it. Runs on the actor (the monitor hops here).
    ///
    /// On an unattended Orchestra run (``autoKillStalledPlatformCommands``) there is no Kill button to
    /// press — the supervisor and its workers run machine-to-machine — so the verdict the monitor
    /// already reached is acted on directly: the process tree is reaped here and the note lands
    /// pre-resolved, never opening an alert that would sit unanswered while the fan-out waits.
    private func reportHostStall(
        stallID: String, label: String, handle: any ProcessHandle, idleSeconds: Int
    ) {
        guard stalledHostHandles[stallID] == nil else { return }  // already alerted (re-arm no-op)
        let pidCount = 1 + hostDescendantPIDs(of: handle.processID).count
        guard !autoKillStalledPlatformCommands else {
            // Same detached, self-bounding SIGTERM→SIGKILL over the whole tree the Kill button uses.
            // `runOnHost`'s `waitForExit` then returns and drains `killedHostStalls` to tell the
            // agent why its command died.
            killedHostStalls[stallID] = .unattended
            Task { await handle.terminateTree() }
            emit(
                .note(NoteEvent(
                    text: "Host command “\(label)” looks hung — no output for \(idleSeconds)s and "
                        + "near-zero CPU and disk I/O. Nothing is watching this Orchestra run, so "
                        + "its process tree was killed automatically.",
                    icon: "xmark.octagon",
                    processStall: ProcessStallNote(
                        id: stallID, label: label, pidCount: pidCount, idleSeconds: idleSeconds,
                        resolution: "killed"))),
                nativeType: nil)
            return
        }
        stalledHostHandles[stallID] = handle
        let text = "Host command “\(label)” looks hung — no output for \(idleSeconds)s and near-zero "
            + "CPU. It may be wedged; kill it, or keep waiting."
        emit(
            .note(NoteEvent(
                text: text,
                icon: "exclamationmark.triangle",
                processStall: ProcessStallNote(
                    id: stallID, label: label, pidCount: pidCount, idleSeconds: idleSeconds))),
            nativeType: nil)
    }

    /// The stall self-resolved (the command produced output again, or exited before the user acted):
    /// close out the alert with a follow-up note. Only fires when an alert was actually live.
    private func resolveHostStallInternal(stallID: String, resolution: String) {
        guard stalledHostHandles[stallID] != nil else { return }
        stalledHostHandles[stallID] = nil
        let text: String = resolution == StallResolution.resumed.rawValue
            ? "The host command started producing output again — no longer looks hung."
            : "The host command exited on its own."
        emit(
            .note(NoteEvent(
                text: text,
                icon: "checkmark.circle",
                processStall: ProcessStallNote(
                    id: stallID, label: "", pidCount: 0, idleSeconds: 0, resolution: resolution))),
                nativeType: nil)
    }

    /// Container sibling of ``reportHostStall``. The resource verdict comes from guest container
    /// statistics (CPU + cumulative block I/O), while termination uses the handle's guest process-
    /// group signaling rather than the host process-tree walker.
    private func reportContainerStall(
        stallID: String, label: String, handle: any ProcessHandle, idleSeconds: Int
    ) {
        guard stalledContainerHandles[stallID] == nil else { return }
        guard !autoKillStalledPlatformCommands else {
            killedContainerStalls[stallID] = .unattended
            Task { await handle.terminate() }
            emit(
                .note(NoteEvent(
                    text: "Linux container command “\(label)” looks hung — no output for "
                        + "\(idleSeconds)s and near-zero CPU and disk I/O. Nothing is watching this "
                        + "Orchestra run, so its guest process group was killed automatically.",
                    icon: "xmark.octagon",
                    processStall: ProcessStallNote(
                        id: stallID, label: label, pidCount: 1, idleSeconds: idleSeconds,
                        location: "Linux container",
                        resolution: "killed"))),
                nativeType: nil)
            return
        }
        stalledContainerHandles[stallID] = handle
        emit(
            .note(NoteEvent(
                text: "Linux container command “\(label)” looks hung — no output for "
                    + "\(idleSeconds)s and near-zero CPU and disk I/O. It may be wedged; kill it, "
                    + "or keep waiting.",
                icon: "exclamationmark.triangle",
                processStall: ProcessStallNote(
                    id: stallID, label: label, pidCount: 1, idleSeconds: idleSeconds,
                    location: "Linux container"))),
            nativeType: nil)
    }

    private func resolveContainerStallInternal(stallID: String, resolution: String) {
        guard stalledContainerHandles[stallID] != nil else { return }
        stalledContainerHandles[stallID] = nil
        let text = resolution == StallResolution.resumed.rawValue
            ? "The Linux container command started making progress again — no longer looks hung."
            : "The Linux container command exited on its own."
        emit(
            .note(NoteEvent(
                text: text,
                icon: "checkmark.circle",
                processStall: ProcessStallNote(
                    id: stallID, label: "", pidCount: 0, idleSeconds: 0,
                    location: "Linux container",
                    resolution: resolution))),
            nativeType: nil)
    }

    /// The user resolved a live stall alert from the transcript: `kill` tears down the command's whole
    /// process tree (its `runOnHost` `waitForExit` then returns a terminated result), otherwise the
    /// alert is just dismissed and the command keeps running. Emits the closing resolution note.
    func resolveProcessStall(stallID: String, kill: Bool) async {
        if let handle = stalledHostHandles.removeValue(forKey: stallID) {
            if kill {
                // Record the cause before starting termination: `runOnHost` can observe the exit as
                // soon as the detached reap begins, and its reply must not race ahead of this marker.
                killedHostStalls[stallID] = .user
                // Detached, self-bounding SIGTERM→SIGKILL over the whole tree — same reap Stop uses.
                Task { await handle.terminateTree() }
                emit(
                    .note(NoteEvent(
                        text: "Killed the hung host command's process tree.",
                        icon: "xmark.octagon",
                        processStall: ProcessStallNote(
                            id: stallID, label: "", pidCount: 0, idleSeconds: 0,
                            resolution: "killed"))),
                    nativeType: nil)
            } else {
                emit(
                    .note(NoteEvent(
                        text: "Dismissed the hang alert — the host command is still running.",
                        icon: "bell.slash",
                        processStall: ProcessStallNote(
                            id: stallID, label: "", pidCount: 0, idleSeconds: 0,
                            resolution: "dismissed"))),
                    nativeType: nil)
            }
            return
        }

        guard let handle = stalledContainerHandles.removeValue(forKey: stallID) else { return }
        if kill {
            killedContainerStalls[stallID] = .user
            Task { await handle.terminate() }
            emit(
                .note(NoteEvent(
                    text: "Killed the hung Linux container command's guest process group.",
                    icon: "xmark.octagon",
                    processStall: ProcessStallNote(
                        id: stallID, label: "", pidCount: 0, idleSeconds: 0,
                        location: "Linux container",
                        resolution: "killed"))),
                nativeType: nil)
        } else {
            emit(
                .note(NoteEvent(
                    text: "Dismissed the hang alert — the Linux container command is still running.",
                    icon: "bell.slash",
                    processStall: ProcessStallNote(
                        id: stallID, label: "", pidCount: 0, idleSeconds: 0,
                        location: "Linux container",
                        resolution: "dismissed"))),
                nativeType: nil)
        }
    }

    /// Reap every in-flight platform command. Host commands need a host process-tree walk; container
    /// handles signal their guest process group directly. Called on session teardown, while Stop uses
    /// the non-blocking sibling in ``interruptPlatformToolProcesses``.
    func reapInFlightPlatformCommands() async {
        let hostHandles = Array(inFlightHostHandles.values)
        inFlightHostHandles.removeAll()
        let containerHandles = Array(inFlightContainerHandles.values)
        inFlightContainerHandles.removeAll()
        guard !hostHandles.isEmpty || !containerHandles.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for handle in hostHandles {
                group.addTask { await handle.terminateTree() }
            }
            for handle in containerHandles {
                group.addTask { await handle.terminate() }
            }
        }
    }

    /// Collect a line stream into one string, capped so a runaway build log can't blow up
    /// the tool result the agent reads back.
    private static func collect(_ stream: AsyncThrowingStream<Data, Error>, cap: Int = 64 * 1024)
        async -> String
    {
        var data = Data()
        var truncated = false
        do {
            for try await line in stream {
                if data.count < cap {
                    data.append(line)
                    data.append(0x0A)
                } else {
                    truncated = true
                }
            }
        } catch {}
        var text = String(decoding: data, as: UTF8.self)
        if truncated { text += "\n…(output truncated)" }
        return text
    }

    private static func oneLine(_ command: String, max: Int = 80) -> String {
        let flat = command.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return flat.count <= max ? flat : String(flat.prefix(max - 1)) + "…"
    }

    /// Guest-local destination for a detached VM command's stdout/stderr. `/tmp` exists on both VM
    /// families and the random suffix prevents concurrent launches from sharing a log.
    static func longRunningVMLogPath(id: UUID = UUID()) -> String {
        "/tmp/nucleic-vm-exec-\(id.uuidString.lowercased()).log"
    }

    /// The detached guest exec protocol returns its process-group leader PID as the only stdout line.
    static func longRunningPID(from stdout: String) -> Int32? {
        guard let token = stdout.split(whereSeparator: { $0.isWhitespace }).first,
            let pid = Int32(token), pid > 1
        else { return nil }
        return pid
    }
}

// MARK: - Advertised tools

extension NucleicPlatformTools {
    /// The tools ``register(on:token:run:link:)`` and ``registerMonitor(on:token:run:)`` register for
    /// `run`, as the lease's `tools`. It states the registration's own conditions (the grants, plus a
    /// container manager or macOS-VM manager being wired) in registration order, and
    /// `NucleicToolEndpointTests` pins that the list equals what the server serves.
    static func advertisedTools(
        for run: NucleicPlatformToolRun, hasContainerManager: Bool, hasMacVMManager: Bool
    ) -> [AdvertisedTool] {
        typealias S = MCPApprovalServer
        var tools: [AdvertisedTool] = []
        func add(
            _ name: String, _ qualified: String, gated: Bool = false, longRunning: Bool = false,
            replaces: [NativeToolRole] = []
        ) {
            tools.append(
                AdvertisedTool(
                    name: name, qualifiedName: qualified, approvalGated: gated,
                    replacesNative: replaces, longRunning: longRunning))
        }
        add(S.copyArtifactToolName, S.qualifiedCopyArtifactToolName, gated: true)
        if run.allowHostExec {
            add(S.hostExecToolName, S.qualifiedHostExecToolName, gated: true, longRunning: true)
        }
        if run.allowMacVMExec, hasMacVMManager {
            add(S.macVMExecToolName, S.qualifiedMacVMExecToolName, gated: true, longRunning: true)
        }
        if run.allowMacVMComputer, hasMacVMManager {
            add(S.macVMComputerToolName, S.qualifiedMacVMComputerToolName)
            add(S.macVMComputerBatchToolName, S.qualifiedMacVMComputerBatchToolName)
            add(S.macVMOperatorToolName, S.qualifiedMacVMOperatorToolName, gated: true)
            add(S.macVMClearNotificationsToolName, S.qualifiedMacVMClearNotificationsToolName)
        }
        if run.allowMacVMExec || run.allowMacVMComputer, hasMacVMManager {
            add(S.macVMControlToolName, S.qualifiedMacVMControlToolName)
        }
        if run.allowLinuxVMExec, hasMacVMManager {
            add(S.linuxVMExecToolName, S.qualifiedLinuxVMExecToolName, gated: true, longRunning: true)
        }
        if run.allowLinuxVMComputer, hasMacVMManager {
            add(S.linuxVMComputerToolName, S.qualifiedLinuxVMComputerToolName)
            add(S.linuxVMComputerBatchToolName, S.qualifiedLinuxVMComputerBatchToolName)
        }
        if run.allowLinuxVMExec || run.allowLinuxVMComputer, hasMacVMManager {
            add(S.linuxVMControlToolName, S.qualifiedLinuxVMControlToolName)
        }
        if run.allowAgentContainers, hasContainerManager {
            add(S.linuxContainerToolName, S.qualifiedLinuxContainerToolName)
        }
        if run.monitorEventSink != nil {
            add(S.monitorToolName, S.qualifiedMonitorToolName, replaces: [.monitor])
        }
        return tools
    }
}

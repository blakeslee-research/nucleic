import Foundation
import HydrangeaCore

// Host-side git/gh/command/shell report routes (platform plan A2, slice P4).
//
// The in-container `git` and `gh` shims, the command interceptor's bash tracer and the hydrashell agent
// shell all report to the approval server over the control endpoint: `POST /git-event`, `/gh-event`,
// `/command-event` and `/shell-event` (fire-and-forget), and `POST /git-gate` and `/gh-gate` (blocking:
// the shim waits for the user before it commits, pushes or publishes). Claude, Codex app-server, Codex
// exec and ACP each registered the same six handlers on their own server, each with a private copy of
// the six forwarding methods. They live here once. The report handlers feed `ConflictCoordinator`
// (lock release on merge, autoship, the command and activity feeds), the gates are
// ``GitPublishGate`` and ``GitHubPublishGate``, and the gates' approval cards go out through `emit`.
//
// The routes are host work, not an agent concern: a backend that leases the tool endpoint gets them
// registered on the leased server, and one that has not yet moved to the lease calls ``register``
// on its own server with its own collaborators.

struct NucleicReportRoutes: Sendable {
    /// Which of the routes a run's placement installs.
    enum Surface: Sendable, Equatable {
        /// All six: the shims and the bash tracer report, and the gates stand in front of publishes.
        case interceptors
        /// Only `/shell-event`: a sandbox without the shims still lets its `linux_container` children
        /// reuse this control socket for hydrashell.
        case shellOnly
    }

    /// The lock system as the SDK port, for the git and gh observations.
    var editGate: (any HydrangeaEditGatePort)?
    /// The app-side coordinator the command and shell observations still read (the port's
    /// `WorkspaceObservation.command`/`.shell` are a lossy view of the report DTOs).
    var conflictCoordinator: ConflictCoordinator?
    /// The session's approval coordinator, for the gates.
    var approvals: ApprovalCoordinator
    /// The session id, read when a call arrives (a backend learns it per run).
    var sessionID: @Sendable () async -> SessionID?
    var now: @Sendable () -> Date
    /// Transcript events from the gates' approval cards, in order.
    var emit: @Sendable (AgentEvent.Kind, String?) -> Void
    /// False once the session that owns these routes has ended. A gate answers `deny` then, so a
    /// shim that outlives its session never reads silence as consent.
    var isAlive: @Sendable () -> Bool
    /// The run's Auto mode. Auto allows everything, so the gates let commits, pushes and publishes
    /// through without a card.
    var autoApprove: Bool

    init(
        editGate: (any HydrangeaEditGatePort)?,
        conflictCoordinator: ConflictCoordinator?,
        approvals: ApprovalCoordinator,
        sessionID: @escaping @Sendable () async -> SessionID?,
        now: @escaping @Sendable () -> Date,
        emit: @escaping @Sendable (AgentEvent.Kind, String?) -> Void,
        isAlive: @escaping @Sendable () -> Bool = { true },
        autoApprove: Bool = false
    ) {
        self.editGate = editGate
        self.conflictCoordinator = conflictCoordinator
        self.approvals = approvals
        self.sessionID = sessionID
        self.now = now
        self.emit = emit
        self.isAlive = isAlive
        self.autoApprove = autoApprove
    }

    // MARK: - Placement

    /// The routes a run in `container` (nil: a host run) installs.
    ///
    /// A host run on a hydrangeaOS host takes the same routes (docs/HYDRANGEAOS.md N3): on the
    /// Hydrangea runner image the container IS the sandbox (`RunSpec.container = nil`), no shims are
    /// seeded, but `/bin/sh` is hydrashell by the base's divert — so the shell route is that surface's
    /// whole interception layer, and the git/gh convergence in `AppStore.observeShellEvent`
    /// (hydrashell exec events whose argv head is git/gh feed `observeGitOp`/`observeGhOp`,
    /// docs/HYDRASHELL.md §9.4) restores git/gh observation the shims provide elsewhere. The
    /// git/gh/command routes are registered alongside for uniformity; without shims they simply stay
    /// idle. The third disjunct (docs/HYDRASHELL.md §7.7.3) is a host run on a *Mac* with the host
    /// shell set to hydrashell: `hostIsHydrangeaOS` is false on macOS by construction, so without it a
    /// Mac host run would register no `/shell-event` route and hydrashell's posts would 401.
    static func surface(forContainer container: ContainerSpec?) -> Surface? {
        if container?.installGitInterceptor == true
            || (container == nil && CommandInterceptor.hostIsHydrangeaOS)
            || (container == nil && HostShellSettings.hydrashellEnabled)
        {
            return .interceptors
        }
        // Non-Control sandbox runs do not install the git/gh/command shims, but their default
        // `linux_container` children can still reuse this control socket for hydrashell.
        if container != nil { return .shellOnly }
        return nil
    }

    // MARK: - Registration

    /// Register the routes of `surface` under `token`. `shellReport` replaces the default
    /// `/shell-event` handler (the coordinator's `observeShellEvents`) when a caller routes shell
    /// events elsewhere.
    func register(
        on server: MCPApprovalServer, token: String, surface: Surface,
        shellReport: (@Sendable ([MCPApprovalServer.ShellReportCall]) async -> Void)? = nil
    ) async {
        let routes = self
        if surface == .interceptors {
            // Git-interceptor bridge (Nucleic Control containers): the in-container `git` shim
            // reports each mutating git op to `POST /git-event`. Fire-and-forget — record it and
            // return immediately so a report never blocks the agent's git call.
            await server.registerGitReport(token: token) { call in
                Task { await routes.handleGitReport(call) }
            }
            // The *blocking* half of the same shim: before it writes a commit under the user's name
            // or pushes one out, it asks here and waits (``GitPublishGate``).
            await server.registerGitGate(token: token) { call in
                guard routes.isAlive() else {
                    return .deny(reason: "This Nucleic session has ended; nothing was committed.")
                }
                return await routes.gateGitPublish(call)
            }
            // The sibling `gh` shim reports agentic GitHub actions (PR/release/API) to
            // `POST /gh-event`. Same fire-and-forget contract as the git report.
            await server.registerGhReport(token: token) { call in
                Task { await routes.handleGhReport(call) }
            }
            // The *blocking* half of the same shim: before it publishes anything the user's
            // colleagues can read, it asks here and waits (``GitHubPublishGate``).
            await server.registerGhGate(token: token) { call in
                guard routes.isAlive() else {
                    return .deny(reason: "This Nucleic session has ended; nothing was posted.")
                }
                return await routes.gateGhPublish(call)
            }
            // The non-git command interceptor (shims + bash tracer) reports to `/command-event`
            // under the same gate/token — every command the agent's shell ran, for the GUI feed
            // and logs. Also fire-and-forget so a report never blocks the agent.
            await server.registerCommandReport(token: token) { call in
                Task { await routes.handleCommandReport(call) }
            }
        }
        // The hydrashell agent shell's exec gate reports to `/shell-event` under the same
        // gate/token (docs/HYDRASHELL.md §6) — ground-truth exec/cd/export/fallback events for
        // the feeds. Same fire-and-forget contract.
        await server.registerShellReport(token: token) { calls in
            Task {
                if let shellReport {
                    await shellReport(calls)
                } else {
                    await routes.handleShellReport(calls)
                }
            }
        }
    }

    // MARK: - Handlers

    /// Forward a ground-truth git op reported by the in-container interceptor shim to the host via
    /// the lock system. `AppStore` owns the semantics: releasing file locks the moment a merge lands
    /// ([[git-event]] → the lock system) and recording an agent-performed merge as an autoship ship.
    /// Best-effort: dropped when there's no gate (pipeline tests).
    func handleGitReport(_ call: MCPApprovalServer.GitReportCall) async {
        guard let session = await sessionID(), let editGate else { return }
        await editGate.observe(.gitOp(argv: call.argv, exitCode: call.exitCode), session: session)
    }

    /// Forward a ground-truth `gh` action reported by the in-container interceptor shim to the host
    /// via the lock system — the same seam as ``handleGitReport(_:)``. `AppStore` records the agentic
    /// GitHub action (open/merge a PR, cut a release, …) in the Control activity feed. Best-effort:
    /// dropped when there's no gate (pipeline tests).
    func handleGhReport(_ call: MCPApprovalServer.GhReportCall) async {
        guard let session = await sessionID(), let editGate else { return }
        await editGate.observe(.ghOp(argv: call.argv, exitCode: call.exitCode), session: session)
    }

    /// Decide whether the in-container `gh` shim may publish this command — the *blocking* seam
    /// (`POST /gh-gate`) that stands in front of anything the user's colleagues would read. Reads
    /// and non-publishing ops resolve `.allow` without prompting; a real publish surfaces an
    /// approval card and suspends here until the user answers. See ``GitHubPublishGate``.
    func gateGhPublish(_ call: MCPApprovalServer.GhGateCall) async
        -> MCPApprovalServer.GhGateDecision
    {
        let session = await sessionID() ?? SessionID(rawValue: "unknown")
        return await GitHubPublishGate.decide(
            call,
            sessionID: session,
            approvals: approvals,
            autoApprove: autoApprove,
            now: now,
            emit: { emit($0, nil) })
    }

    /// Decide whether the in-container `git` shim may commit or push — the sibling seam
    /// (`POST /git-gate`) standing in front of anything that lands under the user's name. Reads and
    /// non-writing ops resolve `.allow` without prompting; a commit or push surfaces an approval
    /// card and suspends here until the user answers. See ``GitPublishGate``.
    func gateGitPublish(_ call: MCPApprovalServer.GitGateCall) async
        -> MCPApprovalServer.GitGateDecision
    {
        let session = await sessionID() ?? SessionID(rawValue: "unknown")
        return await GitPublishGate.decide(
            call,
            sessionID: session,
            approvals: approvals,
            autoApprove: autoApprove,
            now: now,
            emit: { emit($0, nil) })
    }

    /// Forward a non-git command the interceptor reported (shim or bash tracer) to the host via
    /// the shared `ConflictCoordinator` — the same seam `handleGitReport` uses. `AppStore` owns the
    /// semantics: classify, gate to Nucleic Control sessions, and record into the command-activity
    /// feed + structured log. Best-effort: dropped when there's no coordinator (pipeline tests).
    func handleCommandReport(_ call: MCPApprovalServer.CommandReportCall) async {
        guard let session = await sessionID(), let conflictCoordinator else { return }
        await conflictCoordinator.observeCommand(sessionID: session, call: call)
    }

    /// Forward a hydrashell agent-shell event (`/shell-event`) to the host via the shared
    /// `ConflictCoordinator` — the same seam as ``handleCommandReport(_:)``. `AppStore` owns the
    /// semantics: converge exec events onto the command/git/gh feeds and log shell state changes
    /// (docs/HYDRASHELL.md §9). Best-effort: dropped when there's no coordinator (pipeline tests).
    func handleShellReport(_ calls: [MCPApprovalServer.ShellReportCall]) async {
        guard let session = await sessionID(), let conflictCoordinator else { return }
        await conflictCoordinator.observeShellEvents(sessionID: session, calls: calls)
    }
}

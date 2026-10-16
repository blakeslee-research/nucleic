import Foundation

// What a backend does with the host it is constructed with (hydrangea/docs/HYDRANGEA_PLUGINS_A2_PLAN.md
// slice "thread the host in"). The five backends take `host: (any HydrangeaRuntimeHost)?` beside the
// concrete services they still hold, and reach the lock system through the host's edit-gate port when
// one is threaded. With no host (tests, the spike) they fall back to the `ConflictCoordinator` they were
// built with, which is itself the port (`extension ConflictCoordinator: HydrangeaEditGatePort`); in the
// app the host's gate IS that same coordinator, so threading the host changes no behavior.

/// The edit-gate port a backend consults: the host's when threaded, else the coordinator wired at init.
/// `nil` when the process runs no lock system, which lets every edit through. A host that carries no
/// gate of its own does not strip a coordinator the backend was explicitly built with.
func resolveBackendEditGate(
    host: (any HydrangeaRuntimeHost)?, coordinator: ConflictCoordinator?
) -> (any HydrangeaEditGatePort)? {
    if let gate = host?.editGate { return gate }
    return coordinator
}

extension EditClearance {
    /// The agent-facing refusal, or `nil` when the edit may proceed. The app's gate parks real lock
    /// contention inside the call, so `.wait` never comes back from it. A gate that does return one
    /// is saying the edit is not clear yet, and a backend has no way to retry on the host's behalf, so
    /// it is refused with the gate's note rather than let through unlocked.
    var denialReason: String? {
        switch self {
        case .clear: return nil
        case .wait(let note): return note
        case .deny(let reason): return reason
        }
    }
}

// How a backend runs in a container (A2 P6): it prepares the workspace through the host's workspace
// port with its tool lease (`NucleicWorkspaceExec.resolved`), attaches the run, launches the agent,
// and at teardown detaches and releases. The attachment owns the turn-activity publisher and the
// restart callback; the backend feeds the publisher through this value and settles a reported loss.

/// The attached run's activity feed, as a backend's decode loop publishes to it: the same `publish`
/// shape the backends called on their own `ContainerTurnActivityPublisher` before the attachment
/// took it over, forwarded to the workspace port.
struct BackendRunActivity: Sendable {
    let workspaces: any HydrangeaWorkspaceExecPort
    let attachment: WorkspaceRunAttachment

    func publish(
        _ kind: ContainerTurnActivityKind,
        at nanos: UInt64 = DispatchTime.now().uptimeNanoseconds,
        expectsActivity: Bool? = nil
    ) {
        workspaces.noteRunActivity(
            attachment, kind, atUptimeNanos: nanos, expectsActivity: expectsActivity)
    }
}

import Foundation

/// Availability policy for cross-turn background watches — Nucleic's `nucleic_monitor` and the
/// provider-native `Monitor` it replaces.
///
/// Arming a watch is a promise to wake the session in a *later* turn, and that promise only means
/// something for a chat someone keeps reading. A machine-spawned worker owns exactly one autonomous
/// turn: the moment it ends, its final message is delivered to the supervisor as the worker's report
/// and the supervisor moves on. A watch armed there fires into a chat nobody is waiting on, and the
/// thing the worker was supposed to wait for lands after the answer it already gave — so a worker
/// that must wait has to block *inside* its turn instead. The tool is therefore withheld from
/// workers rather than left as a trap, and a worker that calls it anyway is told why.
enum MonitorToolPolicy {
    /// Whether this run is a machine-spawned worker. `RunSpec.orchestraAskSupervisorHandler` is the
    /// established worker marker — the app injects it iff the session was spawned by another session
    /// (`spawnedBy != nil`), covering both Orchestra workers and the blocking `nucleic_worker`
    /// spawner used by ordinary chats.
    static func isManagedWorker(_ run: RunSpec) -> Bool {
        run.orchestraAskSupervisorHandler != nil
    }

    /// Whether `nucleic_monitor` may be registered, advertised, and pre-allowed for this run: the
    /// host has to have wired an event sink, and the run must not be a worker.
    static func monitorAvailable(to run: RunSpec) -> Bool {
        run.monitorEventSink != nil && !isManagedWorker(run)
    }

    /// Claude Code's native background-watch tool, whose name is what an approval call carries.
    static let nativeMonitorToolName = "Monitor"

    /// Whether an approval call names a monitor tool: the provider-native `Monitor` or
    /// `nucleic_monitor` in either its bare or MCP-qualified form (an unregistered MCP tool still
    /// reaches the permission path, which is where a worker's call is caught).
    static func isMonitorTool(_ toolName: String) -> Bool {
        toolName == nativeMonitorToolName
            || toolName == MCPApprovalServer.monitorToolName
            || toolName == MCPApprovalServer.qualifiedMonitorToolName
    }

    /// The refusal a worker gets for *any* monitor tool — the native `Monitor` or `nucleic_monitor`
    /// called from memory. It states the context rule and names the alternative, because a bare
    /// "not available" reads as a transient failure and invites a retry.
    static let workerDenial =
        "The Monitor tool may not be used in your current context: you are a managed worker running "
        + "a single autonomous turn, and nothing re-invokes you once that turn ends — your final "
        + "message goes straight to your supervisor as your report. A watch armed here would fire "
        + "into a chat nobody is waiting on, after you had already answered. If you must wait for "
        + "something, BLOCK on it inside this turn rather than ending the turn: use a foreground "
        + "command that exits when the condition is met (e.g. a shell loop that sleeps and "
        + "re-checks, or waiting on the process directly). Do not end your turn expecting to be "
        + "woken up."
}

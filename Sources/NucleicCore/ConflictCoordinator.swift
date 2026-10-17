import Foundation

/// Shared seam between the per-session backends and the one object that knows about
/// every session (`AppStore`). Injected exactly like `ContainerManager`: created once
/// in the app, captured by the backend factory, and handed to `AppStore`, which
/// registers itself as the arbiter at startup. This breaks the AppStore↔backend cycle.
///
/// **Fail-open**: if no arbiter is attached (tests, early startup) it returns
/// `.noConflict`, so a coordination gap can never block an agent.
public actor ConflictCoordinator {
    /// Held weakly: `AppStore` owns the app's lifetime, not this coordinator.
    private weak var arbiter: (any ConflictArbiter)?

    public init() {}

    public func setArbiter(_ arbiter: any ConflictArbiter) {
        self.arbiter = arbiter
    }

    /// Forward a candidate task to the arbiter for detection + (if needed) the user
    /// prompt. Returns `.noConflict` when nothing is attached.
    public func arbitrate(
        sessionID: SessionID, task: String, files: [String], toolUseID: String? = nil
    ) async -> ArbitrationOutcome {
        guard let arbiter else { return ArbitrationOutcome(.noConflict) }
        let attempt = await LockWaitRecoveryMonitor.shared.begin(
            sessionID: sessionID, task: task, files: files)
        let outcome = await arbiter.arbitrate(
            sessionID: sessionID, task: task, files: files, toolUseID: toolUseID)
        await LockWaitRecoveryMonitor.shared.finish(attempt, outcome: outcome)
        return outcome
    }

    /// Take the file locks a raw-shell write needs *before* the command runs — the Bash-tool twin
    /// of the edit gate (docs/HYDRASHELL.md §5.2, docs/LOCKING.md §4.2).
    ///
    /// `command` is the shell command about to run and `workdir` the directory it runs in (the
    /// container workdir for a sandboxed session, else the host worktree), which is what turns the
    /// command's relative write targets into paths the arbiter can lock. Every named worktree file
    /// the command writes is arbitrated exactly like an `Edit`: contention queues this call until
    /// the holder's work lands, a defer/cancel comes back as a denial, and an update-on-grant
    /// re-ground blocks the command once so the agent re-reads before it overwrites.
    ///
    /// A mutation whose target can't be named statically (`patch` applying a diff, a glob, an
    /// unexpanded `$VAR`) is refused outright: a lock needs a path.
    public func arbitrateShellWrites(
        sessionID: SessionID, command: String, workdir: String?, toolUseID: String?
    ) async -> ShellWriteClearance {
        if let reason = WorktreeMutationGuard.denialReason(command: command) {
            return .deny(reason)
        }
        let writes = WorktreeMutationGuard.lockableWrites(command: command, workdir: workdir)
        guard !writes.isEmpty, arbiter != nil else { return .clear }
        let outcome = await arbitrate(
            sessionID: sessionID, task: command, files: writes, toolUseID: toolUseID)
        switch outcome.resolution {
        // A refusal that came with its own notice explains itself precisely (an Orchestra worker
        // writing outside its assigned file scope, LOCKING §11.3; an update-on-grant merge
        // conflict, §4.5) — use it instead of the generic contention wording, which would
        // misdescribe why the command didn't run.
        //
        // Neither branch tells the agent to stop. Real contention never lands here — `acquire`
        // parks the command until the holder's work lands — so these fire only on a user decision,
        // and a "stop now" is a directive the agent obeys by abandoning the whole turn.
        case .deferred:
            if let notice = outcome.denialNotice { return .deny(notice) }
            return .deny(
                "This command was not run: it writes \(Self.pathList(writes)), which overlaps work "
                    + "another active Nucleic agent has in progress, and the user filed it on "
                    + "Nucleic's to-do list to be handled later. Leave those files as they are and "
                    + "carry on with the rest of your task, then tell the user it was deferred.")
        case .cancelled:
            if let notice = outcome.denialNotice { return .deny(notice) }
            return .deny(
                "This command was not run: it writes \(Self.pathList(writes)), which overlaps work "
                    + "another active Nucleic agent has in progress, and the user declined it. "
                    + "Leave those files as they are and carry on with the rest of your task, then "
                    + "tell the user it was declined.")
        case .proceed, .noConflict:
            // Lock held. If update-on-grant pulled a parent change into a file this command is
            // about to overwrite, block it once with the scoped diff so the agent re-grounds; the
            // lock is held, so its retry re-grants instantly and runs (LOCKING §4.5).
            if let notice = outcome.refreshNotice { return .deny(notice) }
            return .clear
        }
    }

    /// Ask whether a tool call's paths reach into a *different* Nucleic project — the misrouted-
    /// prompt guard (docs/PROJECT_MISROUTE.md). Returns the project the prompt was probably meant
    /// for, or nil when the paths are ordinary work.
    ///
    /// This runs in every backend's tool gate ahead of the always-rules and auto-approve, so a
    /// standing "allow always" or Auto mode can't route a whole turn into the wrong repo. A
    /// suspected misroute raises the in-composer card and *suspends here* until the user answers:
    /// "Stay here" returns nil and the call proceeds, "Restart" returns the match and the gate's
    /// only job is to refuse the call. **Fail-open**, as everywhere else here.
    public func checkProjectScope(
        sessionID: SessionID, paths: [String]
    ) async -> ProjectMisrouteMatch? {
        guard let arbiter else { return nil }
        if let promptMatch = await arbiter.projectMisroutePromptTarget(sessionID: sessionID) {
            return promptMatch
        }
        return await arbiter.projectMisrouteTarget(sessionID: sessionID, paths: paths)
    }

    /// The same check for a raw shell command: the paths come from `WorktreeMutationGuard`'s parse
    /// rather than a named tool argument, so the gate doesn't have to know how to read a pipeline.
    public func checkProjectScope(
        sessionID: SessionID, command: String, workdir: String?
    ) async -> ProjectMisrouteMatch? {
        let paths = WorktreeMutationGuard.namedPaths(command: command, workdir: workdir)
        return await checkProjectScope(sessionID: sessionID, paths: paths)
    }

    private static func pathList(_ paths: [String]) -> String {
        let names = paths.map { ($0 as NSString).lastPathComponent }
        return names.count <= 3
            ? names.joined(separator: ", ")
            : "\(names.prefix(3).joined(separator: ", ")) +\(names.count - 3) more"
    }

    /// Forward a git op the interceptor shim observed to the arbiter. Best-effort: dropped when
    /// no arbiter is attached (tests / early startup).
    public func observeGitOp(sessionID: SessionID, argv: [String], exitCode: Int) async {
        await arbiter?.observeGitOp(sessionID: sessionID, argv: argv, exitCode: exitCode)
    }

    /// Forward a `gh` action the interceptor shim observed to the arbiter. Best-effort, as above.
    public func observeGhOp(sessionID: SessionID, argv: [String], exitCode: Int) async {
        await arbiter?.observeGhOp(sessionID: sessionID, argv: argv, exitCode: exitCode)
    }

    /// Forward a non-git command the interceptor observed to the arbiter. Best-effort: dropped
    /// when no arbiter is attached (tests / early startup).
    public func observeCommand(sessionID: SessionID, call: MCPApprovalServer.CommandReportCall) async {
        await arbiter?.observeCommand(sessionID: sessionID, call: call)
    }

    /// Forward one hydrashell batch — every event of a `/shell-event` post, in order — to the arbiter.
    /// Best-effort, as above.
    public func observeShellEvents(
        sessionID: SessionID, calls: [MCPApprovalServer.ShellReportCall]
    ) async {
        guard !calls.isEmpty else { return }
        await arbiter?.observeShellEvents(sessionID: sessionID, calls: calls)
    }

    /// Forward a single hydrashell agent-shell event to the arbiter. Best-effort, as above.
    public func observeShellEvent(sessionID: SessionID, call: MCPApprovalServer.ShellReportCall) async {
        await arbiter?.observeShellEvents(sessionID: sessionID, calls: [call])
    }

    /// Try to claim a host-run slot before a `host_exec` command runs (HOST_EXEC §concurrency).
    /// **Fail-open**: returns `.clear` when no arbiter is attached, so a coordination gap never
    /// blocks a host command.
    public func beginHostCommand(sessionID: SessionID, command: String, override: Bool) async -> HostCommandClearance {
        guard let arbiter else { return .clear }
        return await arbiter.beginHostCommand(sessionID: sessionID, command: command, override: override)
    }

    /// Release a host-run slot. Best-effort: dropped when no arbiter is attached.
    public func endHostCommand(sessionID: SessionID) async {
        await arbiter?.endHostCommand(sessionID: sessionID)
    }

    /// Join the FIFO wait queue for a host-run slot (HOST_EXEC §concurrency). Best-effort: dropped
    /// when no arbiter is attached (nothing to queue behind).
    public func enqueueHostCommandWait(sessionID: SessionID, command: String) async {
        await arbiter?.enqueueHostCommandWait(sessionID: sessionID, command: command)
    }

    /// Poll for a queued waiter's turn (HOST_EXEC §concurrency). **Fail-open**: returns `.clear`
    /// when no arbiter is attached, so a coordination gap never traps a waiter forever.
    public func claimQueuedHostCommand(sessionID: SessionID, command: String) async -> HostCommandClearance {
        guard let arbiter else { return .clear }
        return await arbiter.claimQueuedHostCommand(sessionID: sessionID, command: command)
    }

    /// Leave the wait queue without claiming. Best-effort: dropped when no arbiter is attached.
    public func dequeueHostCommandWait(sessionID: SessionID) async {
        await arbiter?.dequeueHostCommandWait(sessionID: sessionID)
    }
}

// MARK: - Runtime edit-gate port

/// The coordinator is the app's lock arbitration, so it is also the SDK's edit-gate port
/// (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §3.6): the generic DTOs are mapped from
/// ``ArbitrationOutcome``, ``ShellWriteClearance`` and ``ProjectMisrouteMatch``, with the agent-facing
/// texts the backends' own edit gates use today. Fail-open like everything above: with no arbiter
/// attached every edit is `.clear` and nothing is out of scope.
extension ConflictCoordinator: HydrangeaEditGatePort {
    public func clearEdit(
        session: SessionID, task: String, files: [String], toolCallID: String?
    ) async -> EditClearance {
        let outcome = await arbitrate(
            sessionID: session, task: task, files: files, toolUseID: toolCallID)
        switch outcome.resolution {
        // Neither refusal tells the agent to *stop*: real contention parks inside `arbitrate`, so
        // these fire only on the user's own decision, and a "stop now" costs the agent the rest of
        // its turn. A notice the arbiter attached states a specific reason and beats the generic text.
        case .deferred:
            return .deny(
                reason: outcome.denialNotice
                    ?? "This edit was not applied: it overlaps work another active Nucleic agent has "
                    + "in progress, and the user filed it on Nucleic's to-do list to be handled "
                    + "later. Leave these files as they are and carry on with the rest of your "
                    + "task, then tell the user this edit was deferred.")
        case .cancelled:
            return .deny(
                reason: outcome.denialNotice
                    ?? "This edit was not applied: it overlaps work another active Nucleic agent has "
                    + "in progress, and the user declined it. Leave these files as they are and "
                    + "carry on with the rest of your task, then tell the user this edit was "
                    + "declined.")
        case .proceed, .noConflict:
            // Lock held. A refresh notice means update-on-grant pulled a parent change into a file
            // this edit targets: block this one edit so the agent re-grounds (LOCKING §4.5).
            if let notice = outcome.refreshNotice { return .deny(reason: notice) }
            return .clear
        }
    }

    public func clearShellWrites(
        session: SessionID, command: String, workdir: String?, toolCallID: String?
    ) async -> EditClearance {
        switch await arbitrateShellWrites(
            sessionID: session, command: command, workdir: workdir, toolUseID: toolCallID)
        {
        case .clear: return .clear
        case .deny(let reason): return .deny(reason: reason)
        }
    }

    public func checkScope(session: SessionID, paths: [String]) async -> ScopeMismatch? {
        guard let match = await checkProjectScope(sessionID: session, paths: paths) else {
            return nil
        }
        return ScopeMismatch(
            message: ProjectMisroutePrompt.denial(match: match), paths: [match.evidencePath])
    }

    public func observe(_ observation: WorkspaceObservation, session: SessionID) async {
        switch observation {
        case .gitOp(let argv, let exitCode):
            await observeGitOp(sessionID: session, argv: argv, exitCode: exitCode)
        case .ghOp(let argv, let exitCode):
            await observeGhOp(sessionID: session, argv: argv, exitCode: exitCode)
        case .command(let argv, let cwd, let exitCode):
            await observeCommand(
                sessionID: session,
                call: MCPApprovalServer.CommandReportCall(
                    command: argv.first, argv: argv, commandLine: nil, cwd: cwd ?? "",
                    exitCode: exitCode, durationMs: nil, stdout: "", stderr: "", truncated: false,
                    source: .shim, sessionID: session.rawValue))
        case .shell(let observations):
            await observeShellEvents(
                sessionID: session, calls: observations.compactMap { $0.shellReportCall() })
        }
    }
}

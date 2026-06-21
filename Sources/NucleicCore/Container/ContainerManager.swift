import Foundation

/// App-level coordinator for per-session sandbox containers (injected like
/// `GitWorktreeManager`). Owns the lifecycle the `ContainerRuntime` is too low-level to
/// track: keeping one long-lived container per session, an idle timer that stops it after
/// inactivity, teardown on session end, and orphan reconciliation on launch.
///
/// Activity is reference-counted: `ensureRunning` (called at the start of every turn)
/// marks the container busy and disarms the idle timer; `finished` marks the turn done and
/// re-arms it. The container is only stopped when no turn is in flight, so a single
/// long-running turn is never killed mid-flight.
public actor ContainerManager {
    private let runtime: ContainerRuntime

    /// Live per-container bookkeeping, keyed by container name.
    private var active: [String: Int] = [:]              // in-flight turn count
    private var idleTimeouts: [String: TimeInterval] = [:]
    private var idleTimers: [String: Task<Void, Never>] = [:]

    public init(runtime: ContainerRuntime = ContainerRuntime()) {
        self.runtime = runtime
    }

    /// Stable container name for a session. Lowercased because `UUID().uuidString` (hence
    /// `SessionID.short`) is uppercase, while container names are conventionally lowercase
    /// and our reconcile parser matches lowercase hex.
    public nonisolated static func containerName(for session: SessionID) -> String {
        "nucleic-\(session.short.lowercased())"
    }

    /// The single **primary** container shared by all Nucleic Control projects that haven't
    /// opted into per-session containers. Deliberately not of the `nucleic-<8 hex>` shape, so
    /// the reconcile/list parser never mistakes it for a per-session container (and so a
    /// per-session `teardown` — which computes a `nucleic-<short>` name — never removes it).
    /// Its busy/idle lifecycle is ref-counted by name across every control session that uses it.
    /// Also the home of Claude sessions when backend-splitting is on.
    public static let sharedControlContainerName = "nucleic-control"

    /// The separate shared control container for GPT/Codex sessions, used only when
    /// `ContainerServiceSettings.splitControlContainersByBackend` is on — keeping competitive
    /// Claude and GPT agents out of one sandbox where they kill each other's processes. Same
    /// non-`nucleic-<8 hex>` shape, so it's likewise invisible to the per-session list parser.
    public static let codexControlContainerName = "nucleic-control-codex"

    /// Every shared control container name that can exist. Lifecycle sweeps (reconcile, teardown,
    /// status, recreate) iterate this so they stay correct no matter how the split setting is
    /// currently configured — e.g. turning splitting back off still reaps the Codex container.
    public static let allSharedControlContainerNames =
        [sharedControlContainerName, codexControlContainerName]

    /// The shared control container a session should use, given its backend and whether
    /// backend-splitting is on. With splitting off, everything shares `nucleic-control`; with it
    /// on, GPT/Codex sessions get `nucleic-control-codex` while Claude keeps `nucleic-control`.
    public nonisolated static func sharedContainerName(
        for backend: BackendID, split: Bool
    ) -> String {
        (split && backend.isCodexFamily) ? codexControlContainerName : sharedControlContainerName
    }

    /// Ensure the session's container is up and return its name plus the host-gateway IP
    /// (the container's view of the Mac, for routing the approval MCP server). Marks a turn
    /// as in-flight; pair with `finished(name:)`.
    public func ensureRunning(_ spec: ContainerSpec) async throws
        -> (name: String, hostGateway: String)
    {
        cancelIdleTimer(spec.name)
        active[spec.name, default: 0] += 1
        idleTimeouts[spec.name] = spec.idleTimeout
        do {
            try await runtime.ensureRunning(spec)
            let gateway = try await runtime.hostGateway(name: spec.name)
            return (spec.name, gateway)
        } catch {
            // Roll back the activity bump so a failed start doesn't pin the container busy.
            finishBookkeeping(spec.name)
            throw error
        }
    }

    /// Build the `ProcessSpec` that runs `argv` inside the named container (forwards to the
    /// runtime; pure, no lifecycle effect).
    public nonisolated func execProcessSpec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int? = nil, gid: Int? = nil
    ) -> ProcessSpec {
        runtime.execProcessSpec(name: name, workdir: workdir, env: env, argv: argv, uid: uid, gid: gid)
    }

    /// Mark a turn finished. When the last in-flight turn ends, arm the idle timer.
    public func finished(name: String) {
        finishBookkeeping(name)
    }

    private func finishBookkeeping(_ name: String) {
        let remaining = max(0, (active[name] ?? 0) - 1)
        active[name] = remaining
        if remaining == 0 { armIdleTimer(name) }
    }

    /// Stop and remove the session's container. When `waitForActive` is true, first wait for
    /// any in-flight turn in that container to finish (graceful — used when sandboxing is
    /// turned off for a project); otherwise remove immediately (archive/delete). Returns the
    /// container name if it could NOT be removed, so the caller can warn the user; `nil` on
    /// success (including when no such container existed).
    @discardableResult
    public func teardown(_ session: SessionID, waitForActive: Bool = false) async -> String? {
        let name = Self.containerName(for: session)
        if waitForActive { await waitUntilIdle(name) }
        cancelIdleTimer(name)
        active[name] = nil
        idleTimeouts[name] = nil
        let removed = await runtime.remove(name: name)
        return removed ? nil : name
    }

    /// Stop and remove the shared primary control container(s) and clear their bookkeeping. Skips
    /// any container with a turn still in flight (so a sibling control session isn't yanked out)
    /// and any that doesn't exist. Sweeps every shared name — both the Claude and the split-out
    /// Codex container — so a session of either family is reaped. Per-session `teardown` can't
    /// reach these (it derives a `nucleic-<short>` name), so AppStore calls this once the last
    /// control session is gone.
    public func teardownShared() async {
        for name in Self.allSharedControlContainerNames {
            guard (active[name] ?? 0) == 0 else { continue }
            cancelIdleTimer(name)
            active[name] = nil
            idleTimeouts[name] = nil
            await runtime.remove(name: name)
        }
    }

    /// Health of the shared Nucleic Control container(s), for the Control panel. Reports running /
    /// exists if *any* shared control container (Claude or the split-out Codex one) is up. Best-
    /// effort: a running probe (`exec true`) first — the common case — falling back to an existence
    /// check only when none is running.
    public func controlContainerStatus() async -> (exists: Bool, running: Bool) {
        var exists = false
        for name in Self.allSharedControlContainerNames {
            if await runtime.isRunning(name) { return (true, true) }
            if await runtime.containerExists(name) { exists = true }
        }
        return (exists, false)
    }

    /// Live CPU/memory usage of the running shared control container, for the Control panel's
    /// resource monitor. Samples the first shared control container that's actually up (Claude's
    /// `nucleic-control` or the split-out Codex one) — the resources are shared, so either reading
    /// reflects the load. Best-effort: `nil` when none is running or the probe fails.
    public func controlContainerUsage() async -> ContainerResourceSample? {
        // Sample each shared name directly — the probe is itself a `container exec`, which fails
        // (→ nil) against a stopped/absent container, so no separate running check is needed. The
        // first that yields a reading wins, so the common single-container case costs one exec.
        for name in Self.allSharedControlContainerNames {
            if let sample = await runtime.sampleResourceUsage(name: name) { return sample }
        }
        return nil
    }

    /// Post-mortem for an agent that exited 137/SIGKILL in container `name`: was the container
    /// itself taken down, did the kernel OOM-kill, or was it killed while healthy? Forwards to the
    /// runtime; pure lookup, no lifecycle effect. Best-effort.
    public func diagnoseContainerKill(name: String) async -> ContainerKillDiagnosis {
        await runtime.diagnoseKill(name: name)
    }

    /// Suspend until no turn is in flight in `name` (or a safety cap elapses, so a wedged
    /// turn can't block cleanup forever). Awaiting releases the actor, letting `finished`
    /// run and decrement the count.
    private func waitUntilIdle(_ name: String) async {
        let pollNanos: UInt64 = 200_000_000  // 0.2s
        let maxPolls = 3_000                  // ~10 min ceiling
        var polls = 0
        while (active[name] ?? 0) > 0 && polls < maxPolls {
            try? await Task.sleep(nanoseconds: pollNanos)
            polls += 1
        }
    }

    /// On app launch, remove `nucleic-*` containers that don't correspond to a live session.
    /// Also remove the shared primary control container so it is rebuilt fresh on next use —
    /// nothing is exec'ing into it at launch, and recreating it guarantees its bind mounts
    /// (the control base + the sessions dir) reflect the current paths.
    public func reconcile(activeSessions: [SessionID]) async {
        let keep = Set(activeSessions.map { Self.containerName(for: $0) })
        for name in await runtime.list() where !keep.contains(name) {
            await runtime.remove(name: name)
        }
        for name in Self.allSharedControlContainerNames {
            await runtime.remove(name: name)
        }
        // Drop image versions superseded by a bundled-image bump (e.g. an old `nucleic-sandbox:v2`
        // after updating to `v3`) so a relaunch leaves only the current image; the next session
        // rebuilds it on demand. The current tag is preserved (rebuilt only if missing).
        await runtime.pruneObsoleteDefaultImages()
    }

    /// Force a fresh shared Nucleic Control sandbox: stop and remove the shared container and
    /// delete the bundled default image, so the next control session rebuilds the image from the
    /// current Dockerfile and recreates the container. Unconditional (ignores the busy ref-count)
    /// — it's a deliberate "rebuild now" from Settings; a control session mid-turn will have its
    /// container yanked and must retry. Returns once teardown + image delete complete.
    public func recreateShared() async {
        for name in Self.allSharedControlContainerNames {
            cancelIdleTimer(name)
            active[name] = nil
            idleTimeouts[name] = nil
            await runtime.remove(name: name)
        }
        await runtime.removeDefaultImage()
    }

    /// Restart the shared control container(s) in place to reclaim the VM memory Apple's `container`
    /// holds onto while running (per the container docs — freed pages aren't returned to the host
    /// until a restart). Keeps the built image and the per-container instrumentation, so it's much
    /// lighter than `recreateShared`. Skips any container with a turn in flight, so live work isn't
    /// yanked — the user can retry once it's idle. Re-arms nothing; the next turn's `ensureRunning`
    /// takes over the idle bookkeeping.
    public func restartShared() async {
        for name in Self.allSharedControlContainerNames {
            guard (active[name] ?? 0) == 0 else { continue }
            cancelIdleTimer(name)
            await runtime.restart(name: name)
        }
    }

    // MARK: - Idle timer

    private func armIdleTimer(_ name: String) {
        cancelIdleTimer(name)
        let timeout = idleTimeouts[name] ?? TimeInterval(ProjectSandbox.defaultIdleTimeoutSeconds)
        idleTimers[name] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.stopIfIdle(name)
        }
    }

    private func cancelIdleTimer(_ name: String) {
        idleTimers[name]?.cancel()
        idleTimers[name] = nil
    }

    private func stopIfIdle(_ name: String) async {
        idleTimers[name] = nil
        guard (active[name] ?? 0) == 0 else { return }  // a turn snuck in; leave it running
        await runtime.stop(name: name)
    }
}

import Foundation
import HydrangeaProtocol

// The container policy actor, moved from the embedding app by rename (C1 W5 move,
// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.1). Every product value (names, labels, the
// settings-backed policy, the ready steps, where its log lines go) arrives through `WorkspaceNaming`,
// the policy provider, the host delegate, the provisioner and `WorkspaceLog`; an embedding app keeps
// its name shims and product actions in its own extension over this type.

// The recovery vocabulary this actor speaks (attached-run registrations, restart outcomes, turn
// activity records, generation evidence, the emergency lane and its fresh-channel ping) and
// `withCancellingTimeout` live in the SDK (HydrangeaWorkspaces/Container/ContainerRecovery.swift,
// C1 W5), so the manager names no app type.

/// Deadline-bound acknowledgment gate for provider outcome deliveries. Delivery callbacks are
/// deliberately unstructured: a non-cooperative provider cannot hold emergency stop past the
/// absolute deadline, and late completion is harmless because the outcome itself is idempotent.
private final class ContainerOutcomeDeliveryBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var continuation: CheckedContinuation<Bool, Never>?
    private var finished = false

    init(count: Int) {
        remaining = count
    }

    func acknowledge() {
        let continuation = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard !finished, remaining > 0 else { return nil }
            remaining -= 1
            guard remaining == 0 else { return nil }
            finished = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: true)
    }

    func wait(until deadline: ContinuousClock.Instant) async -> Bool {
        await withCheckedContinuation { continuation in
            let complete = lock.withLock { () -> Bool in
                guard !finished else { return true }
                if remaining == 0 {
                    finished = true
                    return true
                }
                self.continuation = continuation
                return false
            }
            if complete {
                continuation.resume(returning: true)
                return
            }
            Task { [weak self] in
                try? await ContinuousClock().sleep(until: deadline)
                self?.expire()
            }
        }
    }

    private func expire() {
        let continuation = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard !finished else { return nil }
            finished = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: false)
    }
}

/// Host-level coordinator for per-session sandbox containers. Owns the lifecycle the container
/// engine (``ContainerWorkspaceEngine``) is too low-level to track: keeping one long-lived container per session, an idle timer that stops it after
/// inactivity, teardown on session end, and on-disk reconciliation on launch.
///
/// Activity is reference-counted: `ensureRunning` (called at the start of every turn)
/// marks the container busy and disarms the idle timer; `finished` marks the turn done and
/// re-arms it. The container is only stopped when no turn is in flight, so a single
/// long-running turn is never killed mid-flight.
public actor ContainerWorkspaceManager {
    // D2 Phase-1 error-surfacing policy. These values are named and intentionally tunable here.
    nonisolated static let crossSessionSilenceQuorum = 3
    nonisolated static let crossSessionSilenceWindowNanos: UInt64 = 10_000_000_000
    /// A run that was part of a cross-session silence incident the fresh-channel probe found
    /// healthy is not stopped by correlation, so it gets one much longer bound of its own: silence
    /// from its onset past this surfaces the recoverable stall error for that run alone. Single runs
    /// in the 2026-11-11 data stayed silent for up to 7 minutes and resumed normally.
    nonisolated static let probedHealthySilenceBoundNanos: UInt64 = 20 * 60 * 1_000_000_000
    /// The longest the cross-session verdict waits for the fresh-channel probe. The probe bounds
    /// itself (three attempts of two seconds, a second apart: about eight seconds), but its per-attempt
    /// timeout waits for a child that ignores cancellation; a probe wedged inside a stalled guest must
    /// not hold the verdict, so past this it reads as failed and the stall is surfaced.
    nonisolated static let crossSessionSilenceProbeVerdictDeadline: Duration = .seconds(20)

    // D4 Phase-1 interim protocol. All policy values are named and intentionally tunable here.
    nonisolated static let emergencyFreshPingFailureQuorum = 3
    nonisolated static let emergencyFreshPingDeadline: Duration = .seconds(2)
    nonisolated static let emergencyFreshPingSpacingNanos: UInt64 = 1_000_000_000
    nonisolated static let emergencySpawnTimeoutQuorum = 2
    nonisolated static let emergencyEvidenceWindow: TimeInterval = 30
    nonisolated static let emergencyStopRequestDeadline: Duration = .seconds(15)
    nonisolated static let emergencyStopCompletionDeadline: Duration = .seconds(5)
    /// How long a removal may run through the engine's graceful stop before the hard stop takes over
    /// (see ``removeBounded(_:)``). A healthy stop returns in well under a second; this only has to
    /// outlast a busy guest flushing, not a wedged one.
    nonisolated static let removalDeadlineSeconds: TimeInterval = 20
    nonisolated static let automaticReplacementLimit = 2
    nonisolated static let automaticReplacementWindow: TimeInterval = 10 * 60

    private struct GenerationKey: Sendable, Hashable {
        let containerName: String
        let generation: ContainerEmergencyGeneration
    }

    private struct AttachedRun: Sendable {
        let id: UUID
        let sessionID: SessionID
        let deliverRestartOutcome: @Sendable (ContainerRestartOutcome) async -> Void
    }

    private struct InterimQuorumState: Sendable {
        var consecutivePingFailures = 0
        var spawnTimeouts: [UUID: Date] = [:]
    }

    private struct LeaseExhaustion: Sendable {
        let run: AttachedRun
        let activity: ContainerTurnActivityRecord
        let isCurrentEpoch: @Sendable () -> Bool
    }

    /// Where a cross-session silence incident stands. `probing`: the verdict is waiting for the
    /// fresh-channel probe. `probedHealthy`: the probe answered, nothing was delivered. `surfaced`:
    /// the stall outcome went to the affected runs.
    private enum SilenceIncidentPhase: Sendable { case probing, probedHealthy, surfaced }

    private var attachedRuns: [GenerationKey: [UUID: AttachedRun]] = [:]
    private var leaseExhaustions: [GenerationKey: [UUID: LeaseExhaustion]] = [:]
    private var silenceSuspectGenerations: Set<GenerationKey> = []
    private var silenceIncidentWindows: [GenerationKey: ClosedRange<UInt64>] = [:]
    private var silenceIncidentPhases: [GenerationKey: SilenceIncidentPhase] = [:]
    private var silenceProbedHealthyRuns: [GenerationKey: Set<UUID>] = [:]
    private var silenceLongBoundTasks: [UUID: Task<Void, Never>] = [:]
    private var silenceOutcomeDeliveredRuns: [GenerationKey: Set<UUID>] = [:]
    private var freshProbeTasks: [GenerationKey: Task<FreshChannelPingResult, Never>] = [:]
    private var interimQuorum: [GenerationKey: InterimQuorumState] = [:]
    private var freshProbeInFlight: Set<GenerationKey> = []
    private var replacementInFlight: Set<GenerationKey> = []
    private var retiringGenerations: Set<GenerationKey> = []
    private var admissionFrozen: [String: ContainerEmergencyGeneration] = [:]
    private var automaticReplacementHistory: [String: [Date]] = [:]
    private var observingSpawnTimeouts = false

    /// The sandbox **mechanism** this policy actor drives, through the SDK's container engine
    /// protocol (C1 W5): the Apple-containerization engine on macOS, the wslc broker engine on
    /// Windows. Public (and nonisolated, since it never changes) so an embedding app's extension can
    /// reach it for its maintenance actions.
    public nonisolated let engine: any ContainerWorkspaceEngine

    /// How this host names its containers (C1 W4). Every name this actor derives — per-session,
    /// scratch, shared control, randomized physical — comes from here, never from a literal.
    public nonisolated let naming: WorkspaceNaming

    /// The host's current policy. Read at each decision rather than captured once, because the host
    /// may replace it at any time (the app reads its settings live, as it always has).
    private let policySource: @Sendable () -> WorkspacePolicy

    /// Product notifications that need more than a value (C1 plan §5.4). Nil in tests and
    /// host-only setups.
    private let delegate: (any WorkspaceHostDelegate)?

    /// The host delegate this manager reports to, so a host value can be recovered from the
    /// managers it built (C1 D6). Nil in tests and host-only setups.
    public nonisolated var hostDelegate: (any WorkspaceHostDelegate)? { delegate }

    /// Product steps run each time a container is ready (``WorkspaceProvisioner/onReady``).
    private let provisioner: (any WorkspaceProvisioner)?

    /// The kernel gate's attach on every successful start; nil for a host without a gate.
    private let gate: (any ContainerGateAttachment)?

    /// Where spawn-timeout evidence for the emergency-replacement quorum comes from; nil disables
    /// that half of the quorum (as it does for an engine without an emergency lane).
    private let spawnTimeouts: (any ContainerSpawnTimeoutSource)?

    /// Where the health lines (activity leases, the emergency-replacement quorum) go.
    private let log: WorkspaceLog

    /// ``removalDeadlineSeconds``, per instance so a test can shorten it.
    private let removalDeadline: TimeInterval

    /// Where the engine keeps its clones, caches and image store — nil for an engine with no local
    /// store. Exposed so the manual reclamation pass can report the bytes it actually freed.
    public nonisolated var sandboxStorageRoot: URL? { engine.localStorageRoot }

    /// Live per-container bookkeeping, keyed by **logical** container name (the stable name in this
    /// type's public API — `containerName(for:)` / `sharedContainerName(for:split:)`).
    private var active: [String: Int] = [:]              // in-flight turn count
    private var idleTimeouts: [String: TimeInterval] = [:]
    private var idleTimers: [String: Task<Void, Never>] = [:]
    /// Container names pinned alive because their session is in a **background wait** — it armed a
    /// monitor and ended the turn to be re-invoked when the watch fires. While pinned, the
    /// idle-stop timer is suppressed (see ``armIdleTimer(_:)``) so a session that's only *waiting*
    /// keeps its sandbox. Set/cleared by ``holdForBackgroundWait(_:)`` / ``releaseBackgroundWait(_:)``
    /// and cleared by teardown. (A command monitor also holds its own `ensureRunning` ref for the
    /// watch's process; this is the broader, monitor-type-agnostic session guarantee.)
    private var pinned: Set<String> = []

    /// The in-flight destructive lifecycle op (idle stop / recovery restart) per logical name.
    /// `ensureRunning` joins this before touching the engine, which closes a TOCTOU race: actors
    /// are not FIFO, so without the join a higher-priority turn's `engine.ensureRunning` could be
    /// scheduled AHEAD of an already-committed idle stop, be handed the still-live container, and
    /// then have it stopped out from under it — killing every session in a shared box. Ops chain
    /// onto any predecessor so registration order is preserved.
    private var pendingLifecycle: [String: Task<Void, Never>] = [:]

    /// A destructive operation on the networking shared by ALL containers. New turns bump their
    /// activity count first, then join this barrier before touching the engine. Per-container
    /// lifecycle operations chain behind it as well, so replacing vmnet can neither overlap a
    /// start nor race an already-committed idle stop.
    private var pendingGlobalLifecycle: Task<Void, Never>?

    /// Logical names with a control-plane recovery already queued, so concurrent stall reports from
    /// several starving sessions collapse into ONE recovery instead of restarting the container
    /// once per session.
    private var recoveryPending: Set<String> = []

    /// DNS is supplied by one shared sandbox network, so failures reported by multiple agents are
    /// one incident. Keep one drain/probe/reset task in flight for the whole manager.
    private var networkRecoveryPending = false

    /// Register `operation` as `name`'s exclusive lifecycle op and wait for it. Chained behind any
    /// prior op for the name; `ensureRunning` awaits the registered task before it talks to the
    /// engine. Must only be *registered* while `active[name] == 0` (the caller checks, with no
    /// suspension between check and call) — that invariant is what guarantees a destructive op can
    /// never overlap a turn: a turn arriving later bumps `active` first and then blocks on the join.
    private func runExclusiveLifecycle(
        _ name: String, _ operation: @escaping @Sendable () async -> Void
    ) async {
        let global = pendingGlobalLifecycle
        let prior = pendingLifecycle[name]
        let task = Task {
            await global?.value
            await prior?.value
            await operation()
        }
        pendingLifecycle[name] = task
        await task.value
        // A completed task left in the map is harmless (a later join returns immediately), and the
        // map holds at most one entry per known container name — no unbounded growth to clean up.
    }

    /// Logical → **physical** container name for this run. The shared per-family control containers
    /// run under a randomized physical name (a stable base + a random fun word, re-rolled each time
    /// the sandbox is created) so an agent that glimpses another sandbox — via `ps`, a stray pid, a
    /// host-exec — can neither recognize it as a sibling nor guess/target it by name. Bookkeeping and
    /// every public method speak logical names; this map is applied only at the engine boundary.
    /// Non-randomized names (the primary shared container, per-session containers) map to themselves.
    /// Populated lazily on `ensureRunning`; an entry is dropped on teardown/recreate so the next
    /// creation re-randomizes, and the whole map resets each app launch.
    private var physicalNames: [String: String] = [:]

    /// Specs for session-owned scratch boxes materialized during this app run. Backend actors are
    /// shorter-lived than the manager (provider switches and controller reconstruction replace a
    /// backend), so keeping the authoritative spec here lets a replacement backend recover the
    /// session's `linux_container` inventory without accepting caller-guessed names. Launch
    /// reconciliation deletes scratch clones, so this intentionally needs no disk persistence.
    private var agentContainerSpecs: [String: ContainerSpec] = [:]

    /// Per logical name, the provisioner's ready steps already settled this run (the app's
    /// `cloudflared` install) — so such a step costs one guest exec per container, not one per turn.
    /// Dropped alongside ``physicalNames`` on teardown/recreate, which is exactly when the guest
    /// filesystem holding what the step installed goes away (an idle stop or in-place restart keeps
    /// the rootfs clone, and with it the install).
    private var readySteps: [String: Set<String>] = [:]

    /// When each logical container last had a turn start or end in it. Only the throwaway
    /// `linux_container` boxes consult it (``reclaimIdleClones(keepSessions:scratchIdleRetention:)``
    /// deletes the clone of one that's been quiet past the retention window) — a session's own
    /// sandbox is kept or dropped by its chat's state instead, which is a better signal than the last
    /// exec. Entries die with the container's other bookkeeping.
    private var lastActivity: [String: Date] = [:]

    /// The policy actor over `engine` (C1 W4). `naming` derives every container name; `policy` is
    /// read at each decision (the per-exec memory cap in shared containers, the fallback idle
    /// timeout); `delegate` hears when a shared control container is *permanently* removed
    /// (``teardownShared()`` / ``recreateShared()``) — idle-stop / restart deliberately do NOT fire
    /// it, since the state scoped to the container (the app's approval server and control socket)
    /// is meant to survive those; `provisioner` runs its ready steps on every start; `gate` hears
    /// every start; `spawnTimeouts` feeds the emergency-replacement quorum; `log` takes the health
    /// lines. A host builds it through its ``WorkspaceHost`` (C1 D5), which supplies every one of these.
    public init(
        engine: any ContainerWorkspaceEngine,
        naming: WorkspaceNaming,
        policy: @escaping @Sendable () -> WorkspacePolicy,
        delegate: (any WorkspaceHostDelegate)? = nil,
        provisioner: (any WorkspaceProvisioner)? = nil,
        gate: (any ContainerGateAttachment)? = nil,
        spawnTimeouts: (any ContainerSpawnTimeoutSource)? = nil,
        log: WorkspaceLog = .silent,
        removalDeadline: TimeInterval? = nil
    ) {
        self.engine = engine
        self.naming = naming
        self.policySource = policy
        self.delegate = delegate
        self.provisioner = provisioner
        self.gate = gate
        self.spawnTimeouts = spawnTimeouts
        self.log = log
        self.removalDeadline = removalDeadline ?? Self.removalDeadlineSeconds
    }

    // MARK: - Randomized physical names

    // Code in this actor reads every name from ``naming``; an embedding app's name statics are its
    // own shims over its `WorkspaceNaming`.

    /// Dictionary of fun / curious / odd words the random sandbox suffix is drawn from. Lowercase,
    /// single tokens (container names are lowercase, hyphen-delimited), and deliberately free of the
    /// channel tags (`local`/`canary`/`beta`/`rc`) so a suffix can never look like a `channelSuffix` and
    /// confuse the disk-GC's channel scoping.
    public nonisolated static let funWords: [String] = [
        "wobble", "kerfuffle", "noodle", "quokka", "zephyr", "pickle", "bumble", "gizmo",
        "waffle", "snazzy", "doodad", "kumquat", "flapjack", "wombat", "gadget", "muffin",
        "pretzel", "narwhal", "tangelo", "bramble", "fiddle", "galoot", "hodgepodge", "jamboree",
        "kazoo", "lollop", "moxie", "nincompoop", "oodles", "persnickety", "quibble", "razzle",
        "skedaddle", "tumbleweed", "umpteen", "vortex", "whirligig", "yonder", "zigzag", "bonbon",
        "cattywampus", "discombobulate", "doozy", "flummox", "gobbledygook", "hullabaloo", "lollygag",
        "malarkey", "nifty", "obelisk", "pumpernickel", "quagmire", "rumpus", "snickerdoodle",
        "thingamajig", "widget", "zonk", "blunderbuss", "cahoots", "dingus", "epiphany", "frippery",
        "gubbins", "haberdash", "iguana", "junket", "kerplunk", "limerick", "mollusk", "nimbus",
        "ottoman", "platypus", "quasar", "rutabaga", "squiggle", "trundle", "ukulele", "vagabond",
        "walrus", "xylophone", "yodel", "ziggurat", "abacus", "bazooka", "conundrum", "dapper",
        "embiggen", "flabbergast", "gizzard", "hobnob", "inkling", "jubilee", "kerchief", "loofah",
        "marmalade", "nugget", "octopus", "paprika", "quokkas", "ricochet", "sasquatch", "tadpole",
        "umbrella", "verbena", "whatsit", "yowza", "zucchini", "bumblebee", "cucumber", "doohickey",
        "fandango", "gargoyle", "hiccup", "jellybean", "kookaburra", "lemur", "meerkat", "noggin",
    ]

    /// Pick a random fun word for a new sandbox.
    public nonisolated static func randomFunWord() -> String { funWords.randomElement() ?? "sandbox" }

    /// The physical name a logical name currently maps to (identity until materialized).
    private func physical(_ logical: String) -> String { physicalNames[logical] ?? logical }

    /// ``physical(_:)`` for a host's extension (the kernel gate's status is keyed on the name the
    /// engine runs a container under).
    public func physicalName(of logical: String) -> String { physical(logical) }

    /// Resolve (allocating on first use) the physical name for `logical`. Randomized control names
    /// get a fresh fun-word physical name — distinct from every other live sandbox's, so the three
    /// split families never collide on a word; everything else maps to itself.
    private func materializePhysical(_ logical: String) -> String {
        if let existing = physicalNames[logical] { return existing }
        guard naming.randomizedControls.contains(logical) else {
            physicalNames[logical] = logical
            return logical
        }
        let used = Set(physicalNames.values)
        var phys = naming.physicalControl(word: Self.randomFunWord())
        var tries = 0
        while used.contains(phys) && tries < 50 {
            phys = naming.physicalControl(word: Self.randomFunWord())
            tries += 1
        }
        physicalNames[logical] = phys
        return phys
    }

    /// Ensure the session's container is up and return its name plus the host-gateway IP
    /// (the container's view of the Mac, for routing the approval MCP server). Marks a turn
    /// as in-flight; pair with `finished(name:)`.
    public func ensureRunning(_ spec: ContainerSpec) async throws
        -> (name: String, hostGateway: String)
    {
        await startSpawnTimeoutObservationIfNeeded()
        cancelIdleTimer(spec.name)
        active[spec.name, default: 0] += 1
        idleTimeouts[spec.name] = spec.idleTimeout
        lastActivity[spec.name] = Date()
        // Join any in-flight idle stop / recovery restart BEFORE touching the engine. The bump
        // above happens first, so no NEW destructive op can register while we wait (they all check
        // `active == 0` with no suspension before registering); the join then guarantees the engine
        // sees our create strictly after the destructive op finished — never a stale live container
        // that's about to be stopped underneath the turn.
        if let pending = pendingGlobalLifecycle {
            await pending.value
        }
        if let pending = pendingLifecycle[spec.name] {
            await pending.value
        }
        do {
            // The engine creates/starts the VM (or returns the already-live one) and hands back
            // the host-gateway address the guest reaches us on — known at interface-allocation
            // time, no in-container `ip route` probe needed. The engine runs it under the randomized
            // physical name; callers keep using the stable logical name (returned here).
            let phys = materializePhysical(spec.name)
            let started = try await engine.ensureRunning(spec.renamed(phys))
            await gate?.containerStarted(spec, physicalName: phys)
            await runReadySteps(spec, physical: phys)
            if spec.name.hasPrefix(naming.scratchNamePrefix) {
                agentContainerSpecs[spec.name] = spec
            }
            // Every engine today reports a gateway; one without (none yet) reaches the host only
            // through the relayed control socket, which needs no address.
            return (spec.name, started.hostGateway ?? "")
        } catch {
            // Roll back the activity bump so a failed start doesn't pin the container busy.
            finishBookkeeping(spec.name)
            throw error
        }
    }

    // The kernel gate (docs/HYDRANGEAOS_KERNEL_GATE.md G3) hears every start through ``gate``, which
    // hands the container's current VM generation to the host's coordinator; the status readout
    // asks that coordinator by ``physicalName(of:)``.

    /// Run the provisioner's ready steps (the app's on-demand `cloudflared` install) before the
    /// turn's first command. Runs on the start path, rather than in the image or the fresh-clone
    /// seed, because a long-lived shared container's rootfs was cloned long before the step was
    /// wanted. Settled steps are memoized per logical name (``readySteps``), so the steady-state cost
    /// is nothing; an unsettled one is retried on the next start. The provisioner sees the spec
    /// under its physical name — the name the engine runs it under.
    private func runReadySteps(_ spec: ContainerSpec, physical phys: String) async {
        guard let provisioner else { return }
        let engine = self.engine
        let settled = await provisioner.onReady(
            spec.renamed(phys), done: readySteps[spec.name] ?? []
        ) { argv, env, user in
            await engine.runCapturing(name: phys, argv: argv, env: env, user: user)
        }
        if !settled.isEmpty { readySteps[spec.name, default: []].formUnion(settled) }
    }

    /// Run `exec` inside the named container, returning a process handle (forwards to the engine;
    /// no lifecycle effect). The handle streams the guest process's stdio over vsock and satisfies
    /// the same `ProcessHandle` contract a host spawn does. The manager owns the exec's memory cap
    /// (below); an embedding app may add its own env-convention form.
    public func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        // A turn which passed `ensureRunning` just before quorum must still join the replacement
        // barrier rather than enter the confirmed-dead generation.
        if admissionFrozen[name] != nil, let pending = pendingLifecycle[name] {
            await pending.value
        }
        // Hard per-session memory ceiling, opt-in and ONLY for the shared control container (per-session
        // sandbox containers already run one session each, so a cap there would just throttle that one
        // session). When set, each control-session exec gets its own cgroup `memory.max` so one session
        // can't consume the whole shared box before its own OOM. nil = off (the policy's
        // `perExecMemoryCapBytes`; the app maps `controlPerSessionMemoryGiB`, 0 → nil).
        var exec = exec
        exec.memoryLimitBytes = nil
        if naming.allSharedControls.contains(name) {
            exec.memoryLimitBytes = policySource().resources.perExecMemoryCapBytes
        }
        return try await engine.exec(physical(name), exec)
    }

    /// Mark a turn finished. When the last in-flight turn ends, arm the idle timer.
    public func finished(name: String) {
        finishBookkeeping(name)
    }

    /// Register one live run against the currently retained VM generation. The callback is the
    /// provider-owned outcome path; it must be idempotent because a run watchdog may settle first.
    public func registerContainerAttachedRun(
        sessionID: SessionID,
        containerName: String,
        deliverRestartOutcome: @escaping @Sendable (ContainerRestartOutcome) async -> Void
    ) async -> ContainerAttachedRunRegistration? {
        await startSpawnTimeoutObservationIfNeeded()
        guard let generation = await emergencyGeneration(for: containerName) else { return nil }
        let registration = ContainerAttachedRunRegistration(
            id: UUID(), containerName: containerName, generation: generation)
        let key = GenerationKey(containerName: containerName, generation: generation)
        attachedRuns[key, default: [:]][registration.id] = AttachedRun(
            id: registration.id, sessionID: sessionID,
            deliverRestartOutcome: deliverRestartOutcome)
        return registration
    }

    /// Remove one run attachment. Late unregister after replacement is intentionally a no-op.
    public func unregisterContainerAttachedRun(_ registration: ContainerAttachedRunRegistration) {
        let key = GenerationKey(
            containerName: registration.containerName, generation: registration.generation)
        attachedRuns[key]?[registration.id] = nil
        leaseExhaustions[key]?[registration.id] = nil
        silenceOutcomeDeliveredRuns[key]?.remove(registration.id)
        silenceProbedHealthyRuns[key]?.remove(registration.id)
        silenceLongBoundTasks.removeValue(forKey: registration.id)?.cancel()
        // The last remembered run of a probed-healthy incident leaving ends it, as a resume does.
        if silenceIncidentPhases[key] == .probedHealthy,
           silenceProbedHealthyRuns[key]?.isEmpty ?? true {
            clearSilenceIncident(for: key)
            log.notice(
                "generation_health event=cross_session_silence_resolved container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) action=none")
        }
        if attachedRuns[key]?.isEmpty == true {
            attachedRuns[key] = nil
            leaseExhaustions[key] = nil
            silenceSuspectGenerations.remove(key)
            silenceIncidentWindows[key] = nil
            silenceIncidentPhases[key] = nil
            silenceProbedHealthyRuns[key] = nil
            silenceOutcomeDeliveredRuns[key] = nil
        }
    }

    /// One attached turn exhausted its 90-second expected-activity lease. Correlation is entirely
    /// generation-scoped: a stale registration, fewer than K attached sessions, or onsets spread
    /// beyond the ten-second window can never create a container-wide signal.
    public func expectedActivityLeaseExhausted(
        registration: ContainerAttachedRunRegistration,
        activity: ContainerTurnActivityRecord,
        isCurrentEpoch: @escaping @Sendable () -> Bool
    ) async {
        let key = GenerationKey(
            containerName: registration.containerName, generation: registration.generation)
        guard !retiringGenerations.contains(key),
              let run = attachedRuns[key]?[registration.id], isCurrentEpoch()
        else { return }

        leaseExhaustions[key, default: [:]][registration.id] = LeaseExhaustion(
            run: run, activity: activity, isCurrentEpoch: isCurrentEpoch)
        let attachedCount = attachedRuns[key]?.count ?? 0
        log.error(
            "activity_lease exhausted container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) session=\(run.sessionID.rawValue, privacy: .public) run=\(run.id.uuidString, privacy: .public) silence_onset_nanos=\(activity.silenceOnsetNanos, privacy: .public) last_event=\(activity.lastEvent.rawValue, privacy: .public) expected=\(activity.expectedActivity.rawValue, privacy: .public) attached_sessions=\(attachedCount, privacy: .public)")

        // Runs whose leases expire just after the Kth reporter are part of the already-filed
        // incident when their onset still fits its ten-second span. The first K may tear down
        // quickly, so this check intentionally precedes the current attached-count guard.
        if let incident = silenceIncidentWindows[key] {
            let lower = min(incident.lowerBound, activity.silenceOnsetNanos)
            let upper = max(incident.upperBound, activity.silenceOnsetNanos)
            if upper - lower <= Self.crossSessionSilenceWindowNanos {
                switch silenceIncidentPhases[key] {
                case .probing:
                    // The verdict is still waiting for the probe. Widen the window; the verdict
                    // collects every exhausted run inside it when the probe settles.
                    silenceIncidentWindows[key] = lower...upper
                    log.info(
                        "activity_correlation decision=late_affected_run_awaiting_probe container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) session=\(run.sessionID.rawValue, privacy: .public)")
                    return
                case .probedHealthy:
                    // The probe found the generation healthy: note the run, stop nothing, and
                    // hold it to the long per-run bound.
                    if silenceProbedHealthyRuns[key, default: []].insert(run.id).inserted {
                        silenceIncidentWindows[key] = lower...upper
                        log.notice(
                            "activity_correlation decision=late_affected_run_probed_healthy container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) session=\(run.sessionID.rawValue, privacy: .public) last_event=\(activity.lastEvent.rawValue, privacy: .public) expected=\(activity.expectedActivity.rawValue, privacy: .public) action=none")
                        armSilenceLongBound(
                            for: key,
                            item: LeaseExhaustion(
                                run: run, activity: activity, isCurrentEpoch: isCurrentEpoch))
                    }
                    return
                case .surfaced, nil:
                    break
                }
                var delivered = silenceOutcomeDeliveredRuns[key] ?? []
                if delivered.insert(run.id).inserted {
                    silenceOutcomeDeliveredRuns[key] = delivered
                    silenceIncidentWindows[key] = lower...upper
                    log.error(
                        "activity_correlation decision=late_affected_run container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) session=\(run.sessionID.rawValue, privacy: .public) last_event=\(activity.lastEvent.rawValue, privacy: .public) expected=\(activity.expectedActivity.rawValue, privacy: .public)")
                    await deliverSharedContainerStallOutcome(for: key, affected: [
                        LeaseExhaustion(
                            run: run, activity: activity, isCurrentEpoch: isCurrentEpoch)
                    ])
                }
                return
            }
        }

        guard attachedCount >= Self.crossSessionSilenceQuorum else {
            log.info(
                "activity_correlation decision=insufficient_attached_sessions container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attached_sessions=\(attachedCount, privacy: .public) required=\(Self.crossSessionSilenceQuorum, privacy: .public)")
            return
        }
        await correlateSilence(for: key, afterProbe: false)
    }

    /// Correlate the generation's exhausted runs and act on any cluster: open (and probe) a new
    /// incident, or add runs to a surfaced one. Runs again once a probe settles (`afterProbe`), so a
    /// cluster that formed outside the incident while its probe was in flight is not left waiting
    /// for some later exhaustion that may never come.
    private func correlateSilence(for key: GenerationKey, afterProbe: Bool) async {
        leaseExhaustions[key] = leaseExhaustions[key]?.filter { _, item in
            item.isCurrentEpoch()
                && attachedRuns[key]?[item.run.id] != nil
        }
        // Runs already probed healthy belong to the incident that was probed; they must not
        // re-correlate into a new one when an unrelated run exhausts later.
        let alreadyProbed = silenceIncidentPhases[key] == .probedHealthy
            ? (silenceProbedHealthyRuns[key] ?? []) : []
        let sorted = (leaseExhaustions[key] ?? [:]).values
            .filter { !alreadyProbed.contains($0.run.id) }
            .sorted { $0.activity.silenceOnsetNanos < $1.activity.silenceOnsetNanos }
        var left = 0
        var correlatedIDs: Set<UUID> = []
        for right in sorted.indices {
            while left < right,
                  sorted[right].activity.silenceOnsetNanos
                    &- sorted[left].activity.silenceOnsetNanos
                    > Self.crossSessionSilenceWindowNanos
            {
                left += 1
            }
            if right - left + 1 >= Self.crossSessionSilenceQuorum {
                correlatedIDs.formUnion(sorted[left...right].map(\.run.id))
            }
        }
        guard !correlatedIDs.isEmpty else {
            guard !afterProbe else { return }
            log.info(
                "activity_correlation decision=onsets_outside_window container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) exhausted_sessions=\(sorted.count, privacy: .public) window_seconds=\(Self.crossSessionSilenceWindowNanos / 1_000_000_000, privacy: .public)")
            return
        }
        let correlated = sorted.filter { correlatedIDs.contains($0.run.id) }

        // A new incident opens when nothing is filed for this generation, or when the previous
        // incident was probed healthy and these onsets fall outside its window (the window check
        // above already absorbed the ones inside it). A surfaced incident keeps today's behavior:
        // further runs are added without another probe.
        let startsIncident: Bool
        switch silenceIncidentPhases[key] {
        case nil:
            silenceSuspectGenerations.insert(key)
            startsIncident = true
        case .probedHealthy:
            startsIncident = true
        case .surfaced:
            startsIncident = false
        case .probing:
            // Another cluster outside the window of the incident still waiting for its probe. Its
            // exhaustions are recorded and judged once that probe settles (see the startsIncident
            // branch below), under whatever phase it settles to.
            log.info(
                "activity_correlation decision=onsets_outside_probing_incident container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) exhausted_sessions=\(correlated.count, privacy: .public)")
            return
        }
        if startsIncident,
           let first = correlated.first?.activity.silenceOnsetNanos,
           let last = correlated.last?.activity.silenceOnsetNanos {
            silenceIncidentWindows[key] = first...last
        }
        let diagnostics = correlated.map {
            "\($0.run.sessionID.rawValue):last=\($0.activity.lastEvent.rawValue),expected=\($0.activity.expectedActivity.rawValue)"
        }.joined(separator: ";")

        if startsIncident {
            silenceIncidentPhases[key] = .probing
            log.fault(
                "generation_health event=cross_session_silence container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) affected_sessions=\(correlated.count, privacy: .public) activity=\(diagnostics, privacy: .public) action=surface_errors_and_probe_no_restart")
            // Correlation is evidence, not proof of a dead guest: the probe answers first. D2
            // still cannot authorize replacement; this entry point records neither ping nor spawn
            // evidence beyond what the probe itself records.
            let verdict = await crossSessionSilenceProbeVerdict(for: key)
            guard await settleSilenceIncident(for: key, verdict: verdict) else { return }
            // Exhaustions that correlated outside this incident while the probe ran were only
            // recorded; judge them now under the settled phase. Each pass either adds its cluster
            // to the probed-healthy set, which excludes it from the next, or surfaces it.
            await correlateSilence(for: key, afterProbe: true)
            return
        }

        var delivered = silenceOutcomeDeliveredRuns[key] ?? []
        let affected = correlated.filter {
            $0.isCurrentEpoch() && attachedRuns[key]?[$0.run.id] != nil
                && delivered.insert($0.run.id).inserted
        }
        silenceOutcomeDeliveredRuns[key] = delivered
        guard !affected.isEmpty else { return }
        log.error(
            "activity_correlation decision=additional_affected_runs container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) affected_sessions=\(affected.count, privacy: .public) activity=\(diagnostics, privacy: .public)")
        await deliverSharedContainerStallOutcome(for: key, affected: Array(affected))
    }

    /// Run (or join) the fresh-channel probe for a correlated-silence incident and wait for its
    /// result, at most ``crossSessionSilenceProbeVerdictDeadline``. No probe could be started (no
    /// emergency lane, generation retired) or no answer in time reads as a failed probe, which is
    /// what leaves today's behavior of surfacing the errors.
    private func crossSessionSilenceProbeVerdict(for key: GenerationKey) async -> FreshChannelPingResult {
        let task = await startEvidenceProbe(.crossSessionSilence(
            containerName: key.containerName, generation: key.generation.generation))
        guard let task else { return .failed("no fresh channel probe could be started") }
        // Unstructured on purpose: waiting on `task.value` directly would inherit a wedged probe.
        let answered = ContainerOutcomeDeliveryBarrier(count: 1)
        Task {
            _ = await task.value
            answered.acknowledge()
        }
        let deadline = ContinuousClock.now.advanced(by: Self.crossSessionSilenceProbeVerdictDeadline)
        guard await answered.wait(until: deadline) else {
            log.error(
                "activity_correlation decision=probe_verdict_deadline container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) deadline_seconds=\(Self.crossSessionSilenceProbeVerdictDeadline.components.seconds, privacy: .public) action=surface_errors")
            return .failed("fresh channel probe gave no answer within the verdict deadline")
        }
        return await task.value
    }

    /// Apply the probe's answer to the incident that was waiting for it. A responsive probe files the
    /// probed-healthy line and delivers nothing; any other answer surfaces the stall outcome to every
    /// run of the incident that is still exhausted, exactly as the verdict did before the probe was
    /// consulted, and to every run an earlier probe had found healthy that is still silent: the
    /// guest has now failed the probe those runs were spared by. `false` when the incident was no
    /// longer waiting (the generation retired or its state was dropped meanwhile).
    @discardableResult
    private func settleSilenceIncident(
        for key: GenerationKey, verdict: FreshChannelPingResult
    ) async -> Bool {
        guard !retiringGenerations.contains(key), silenceIncidentPhases[key] == .probing else {
            return false
        }
        let window = silenceIncidentWindows[key]
        let members = (leaseExhaustions[key] ?? [:]).values.filter { item in
            item.isCurrentEpoch() && attachedRuns[key]?[item.run.id] != nil
                && (window?.contains(item.activity.silenceOnsetNanos) ?? true)
        }.sorted { $0.activity.silenceOnsetNanos < $1.activity.silenceOnsetNanos }

        guard !members.isEmpty else {
            // Every affected run made progress while the probe ran: nothing is left to stop. Runs an
            // earlier probe found healthy and that are still silent stay held to their long bound.
            log.info(
                "activity_correlation decision=resumed_during_probe container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public)")
            if silenceProbedHealthyRuns[key]?.isEmpty ?? true {
                clearSilenceIncident(for: key)
            } else {
                silenceIncidentPhases[key] = .probedHealthy
                silenceIncidentWindows[key] = nil
            }
            return true
        }

        if case .responsive = verdict {
            silenceIncidentPhases[key] = .probedHealthy
            silenceProbedHealthyRuns[key, default: []].formUnion(members.map(\.run.id))
            log.notice(
                "generation_health event=cross_session_silence_probed_healthy container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) affected_sessions=\(members.count, privacy: .public) action=none")
            for item in members { armSilenceLongBound(for: key, item: item) }
            return true
        }

        let memberIDs = Set(members.map(\.run.id))
        let remembered = (silenceProbedHealthyRuns[key] ?? []).compactMap { id -> LeaseExhaustion? in
            guard !memberIDs.contains(id), let item = leaseExhaustions[key]?[id],
                  item.isCurrentEpoch(), attachedRuns[key]?[id] != nil
            else { return nil }
            return item
        }
        for item in remembered {
            silenceProbedHealthyRuns[key]?.remove(item.run.id)
            silenceLongBoundTasks.removeValue(forKey: item.run.id)?.cancel()
        }
        if !remembered.isEmpty {
            log.error(
                "activity_correlation decision=probed_healthy_runs_surfaced container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) affected_sessions=\(remembered.count, privacy: .public)")
        }
        silenceIncidentPhases[key] = .surfaced
        var delivered = silenceOutcomeDeliveredRuns[key] ?? []
        let affected = (members + remembered).filter { delivered.insert($0.run.id).inserted }
        silenceOutcomeDeliveredRuns[key] = delivered
        guard !affected.isEmpty else { return true }
        await deliverSharedContainerStallOutcome(for: key, affected: affected)
        return true
    }

    /// Drop every piece of cross-session incident state for a generation that has no run left in
    /// it (all resumed, or all left).
    private func clearSilenceIncident(for key: GenerationKey) {
        silenceSuspectGenerations.remove(key)
        silenceIncidentWindows[key] = nil
        silenceIncidentPhases[key] = nil
        silenceProbedHealthyRuns[key] = nil
    }

    /// Hold one run of a probed-healthy incident to the long per-run bound (the correlation that
    /// would have stopped it was set aside because the guest answered). If it is still silent from
    /// the same onset when the bound passes, it alone gets the recoverable stall error.
    private func armSilenceLongBound(for key: GenerationKey, item: LeaseExhaustion) {
        let runID = item.run.id
        silenceLongBoundTasks[runID]?.cancel()
        let now = DispatchTime.now().uptimeNanoseconds
        let deadline = item.activity.silenceOnsetNanos &+ Self.probedHealthySilenceBoundNanos
        let remaining = deadline > now ? deadline - now : 0
        silenceLongBoundTasks[runID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: remaining)
            guard !Task.isCancelled else { return }
            await self?.silenceLongBoundElapsed(for: key, item: item)
        }
    }

    private func silenceLongBoundElapsed(for key: GenerationKey, item: LeaseExhaustion) async {
        // Only the bound of the silence it was armed for: a bound that lost a race with a resume
        // must not touch the task or the record of a later exhaustion of the same run.
        guard leaseExhaustions[key]?[item.run.id]?.activity.activityEpoch
                == item.activity.activityEpoch
        else { return }
        silenceLongBoundTasks[item.run.id] = nil
        guard !retiringGenerations.contains(key), item.isCurrentEpoch(),
              attachedRuns[key]?[item.run.id] != nil,
              silenceProbedHealthyRuns[key]?.remove(item.run.id) != nil
        else { return }
        // A run stopped here is done with correlation: left in the exhaustion records, its old
        // onset could re-form the incident with siblings and probe it again.
        leaseExhaustions[key]?[item.run.id] = nil
        if silenceProbedHealthyRuns[key]?.isEmpty == true, silenceIncidentPhases[key] == .probedHealthy {
            clearSilenceIncident(for: key)
        }
        var delivered = silenceOutcomeDeliveredRuns[key] ?? []
        guard delivered.insert(item.run.id).inserted else { return }
        silenceOutcomeDeliveredRuns[key] = delivered
        log.error(
            "activity_lease long_bound_elapsed container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) session=\(item.run.sessionID.rawValue, privacy: .public) run=\(item.run.id.uuidString, privacy: .public) bound_seconds=\(Self.probedHealthySilenceBoundNanos / 1_000_000_000, privacy: .public) action=surface_error_for_run")
        await deliverSharedContainerStallOutcome(
            for: key, affected: [item],
            message: "This turn received no agent activity for over "
                + "\(Self.probedHealthySilenceBoundNanos / 60_000_000_000) minutes while the shared "
                + "container still answered a health probe. It was stopped with a recoverable "
                + "container-stall error and is safe to retry. The container was not automatically "
                + "restarted.")
    }

    private func deliverSharedContainerStallOutcome(
        for key: GenerationKey, affected: [LeaseExhaustion],
        message: String = "Several sessions in this shared container stopped receiving expected activity. "
            + "This turn was stopped with a recoverable container-stall error and is safe to retry. "
            + "The container was not automatically restarted."
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for item in affected {
                guard item.isCurrentEpoch(), attachedRuns[key]?[item.run.id] != nil else { continue }
                let outcome = ContainerRestartOutcome(
                    containerName: key.containerName,
                    generation: key.generation.generation,
                    handleID: key.generation.handleID,
                    registrationID: item.run.id,
                    activityEpoch: item.activity.activityEpoch,
                    message: message)
                group.addTask {
                    guard item.isCurrentEpoch() else { return }
                    await item.run.deliverRestartOutcome(outcome)
                }
            }
        }
    }

    /// Progress after an exhaustion retracts that session from the live correlation set. It may
    /// exhaust again later with a new silence onset, but a recovered turn cannot help siblings
    /// satisfy the current window.
    public func expectedActivityLeaseResumed(
        _ registration: ContainerAttachedRunRegistration, activityEpoch: UInt64
    ) {
        let key = GenerationKey(
            containerName: registration.containerName, generation: registration.generation)
        guard let exhausted = leaseExhaustions[key]?[registration.id],
              activityEpoch > exhausted.activity.activityEpoch
        else { return }
        leaseExhaustions[key]?.removeValue(forKey: registration.id)
        silenceOutcomeDeliveredRuns[key]?.remove(registration.id)
        log.notice(
            "activity_lease resumed container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) run=\(registration.id.uuidString, privacy: .public)")
        // A run of a probed-healthy incident that made progress is no longer part of it; the
        // incident ends with its last silent run, so a later correlated silence is a new incident
        // and is probed again.
        silenceLongBoundTasks.removeValue(forKey: registration.id)?.cancel()
        silenceProbedHealthyRuns[key]?.remove(registration.id)
        if silenceIncidentPhases[key] == .probedHealthy,
           silenceProbedHealthyRuns[key]?.isEmpty ?? true {
            clearSilenceIncident(for: key)
            log.notice(
                "generation_health event=cross_session_silence_resolved container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) action=none")
        }
    }

    /// Keep the session's containers alive across a **background wait** — it armed a monitor
    /// and ended the turn to be re-invoked when the watch fires. Pins each container name so the
    /// idle-stop timer is suppressed (and cancels any already-armed one) until ``releaseBackgroundWait(_:)``.
    /// Idempotent; does not start a container. Pair with the release.
    ///
    /// Covers the chat's own sandbox AND every throwaway box it created with `linux_container`: the
    /// canonical shape of this wait is "start a scratch container, kick off a build in it, arm a watch
    /// on its log, end the turn", and pinning only the sandbox left that scratch box on its ordinary
    /// idle timer — so it was stopped mid-wait and took the very work being watched down with it.
    public func holdForBackgroundWait(_ session: SessionID) {
        for name in backgroundWaitNames(for: session) {
            pinned.insert(name)
            cancelIdleTimer(name)
        }
    }

    /// Drop a session's background-wait pins (the monitor ended, or the session did other work).
    /// Re-arms the normal idle timer for each container that's now idle. A no-op for a session that
    /// wasn't pinned.
    public func releaseBackgroundWait(_ session: SessionID) {
        for name in backgroundWaitNames(for: session) {
            guard pinned.remove(name) != nil else { continue }
            if (active[name] ?? 0) == 0 { armIdleTimer(name) }
        }
    }

    /// Every container whose life is tied to `session`'s background wait: its own per-session sandbox
    /// plus each `linux_container` scratch box it has materialized. Scratch names are discovered from
    /// this actor's own bookkeeping rather than passed in, so the guarantee holds for boxes created in
    /// any earlier turn and can't drift from what the backend happens to still have in scope.
    ///
    /// A control-project chat runs in a *shared* box that this list deliberately omits: it is
    /// ref-counted across every chat in it, and one waiting chat must not suppress its idle-stop. A
    /// command monitor holds its own `ensureRunning` ref on whatever box it spawned in, which is what
    /// keeps the shared case alive for exactly as long as the watch actually needs it.
    private func backgroundWaitNames(for session: SessionID) -> [String] {
        let prefix = naming.scratchPrefix(for: session)
        return [naming.sessionContainer(for: session)]
            + physicalNames.keys.filter { $0.hasPrefix(prefix) }
    }

    /// Whether the named container is currently **live** (running) in this process, as opposed to
    /// idle-stopped with only its on-disk clone kept. Lets the `linux_container exec` handler tell a
    /// cold restart (worth narrating) from a warm reuse, mirroring `MacVMManager.isRunning`. Maps the
    /// logical name to physical at the engine boundary like every other method; no lifecycle effect.
    public func isRunning(name: String) async -> Bool {
        await engine.isRunning(physical(name))
    }

    /// Point-in-time CPU/memory/I/O activity for one managed container, translated through the
    /// logical→physical name boundary. Scratch-exec stall detection uses this instead of trying to
    /// interpret the guest pid as a host process.
    public func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        await engine.sampleResourceUsage(name: physical(name))
    }

    /// Specs for scratch boxes owned by `session`, including idle-stopped clones. The session prefix
    /// is the ownership boundary: callers cannot recover or address another chat's container even if
    /// they know its logical name.
    public func agentContainerSpecs(for session: SessionID) -> [ContainerSpec] {
        let prefix = naming.scratchPrefix(for: session)
        return agentContainerSpecs.values
            .filter { $0.name.hasPrefix(prefix) }
            .sorted { $0.name < $1.name }
    }

    /// Stop a throwaway container the agent created via `linux_container` (keeps its clone on disk so
    /// a later `exec` can restart it). Clears its activity bookkeeping so no idle timer lingers.
    public func stopAgentContainer(name: String) async {
        cancelIdleTimer(name)
        // The agent asked for this stop, so any background-wait pin on the box is spent — drop it
        // (as `teardown` does) rather than leave a pin that would suppress the idle timer of whatever
        // a later `exec` restarts under the same logical name.
        pinned.remove(name)
        active[name] = nil
        idleTimeouts[name] = nil
        lastActivity[name] = Date()  // stopped, but the clone is still warm — start the clock here
        await engine.stop(name: physical(name))
    }

    /// Stop every container this manager knows about, so the sandbox storage root can be moved out
    /// from under the engine.
    ///
    /// Unlike the idle path this stops pinned and in-flight boxes too: the point is that nothing
    /// holds a file open under the old root while it's copied and deleted. Nothing is *removed* —
    /// each clone is copied to the new location and restarts from there — and every idle timer is
    /// cancelled first so a timer can't fire mid-move against a container that's already gone.
    ///
    /// Sessions aren't harmed by this: a stopped sandbox is re-created on the session's next turn,
    /// which is the same contract the idle stop already relies on. The app relaunches after a move
    /// regardless.
    public func stopAllForRelocation() async {
        let names = Set(active.keys)
            .union(idleTimeouts.keys)
            .union(idleTimers.keys)
            .union(pinned)
            .union(lastActivity.keys)
        for name in names { cancelIdleTimer(name) }
        active.removeAll()
        idleTimeouts.removeAll()
        pinned.removeAll()
        // Ask the engine for its own view as well: a container that outlived this process's
        // bookkeeping (a previous run's clone the engine still has running) holds the root open
        // just as effectively as one we're tracking.
        var physicalNames = Set(names.map { physical($0) })
        physicalNames.formUnion(await engine.list())
        for physicalName in physicalNames.sorted() {
            await engine.stop(name: physicalName)
        }
        lastActivity.removeAll()
    }

    /// Stop and delete a throwaway container the agent created via `linux_container`. Returns true if
    /// it's gone (or never existed). Clears its bookkeeping and physical-name mapping.
    @discardableResult
    public func removeAgentContainer(name: String) async -> Bool {
        cancelIdleTimer(name)
        pinned.remove(name)  // as `stopAgentContainer` — the box is going away, so is its pin
        active[name] = nil
        idleTimeouts[name] = nil
        lastActivity[name] = nil
        let removed = await removeBounded(name)
        physicalNames[name] = nil
        agentContainerSpecs[name] = nil
        readySteps[name] = nil
        return removed
    }

    private func finishBookkeeping(_ name: String) {
        let remaining = max(0, (active[name] ?? 0) - 1)
        active[name] = remaining
        lastActivity[name] = Date()
        if remaining == 0 { armIdleTimer(name) }
    }

    /// ``ContainerWorkspaceEngine/remove(name:)`` that cannot outwait a wedged guest. The engine's
    /// graceful stop speaks to the guest and queues behind the container's own state gate, so a VM
    /// that stopped answering (a runaway build, memory pressure) can hold it forever, and every
    /// caller here — archive, delete, sandbox-off, shared-box teardown — then hangs with it. Past
    /// ``removalDeadline`` the hard-stop lane the recovery quorum uses takes over: request the VM
    /// stop, give it a moment, then retire the generation by force and remove again, which by then
    /// has nothing live to stop. An engine with no lane cannot be forced, so the wait is abandoned
    /// and the container reported as not removed — the callers already surface that as a warning.
    @discardableResult
    private func removeBounded(_ logicalName: String) async -> Bool {
        let physicalName = physical(logicalName)
        let engine = self.engine
        if let removed = await Self.value(
            within: removalDeadline, { await engine.remove(name: physicalName) })
        {
            return removed
        }
        guard let lane = emergencyLane,
            let generation = lane.emergencyGeneration(name: physicalName)
        else {
            log.fault(
                "remove deadline container=\(physicalName, privacy: .public) seconds=\(removalDeadline, privacy: .public) action=abandon_no_emergency_lane")
            return false
        }
        log.fault(
            "remove deadline container=\(physicalName, privacy: .public) generation=\(generation.generation, privacy: .public) seconds=\(removalDeadline, privacy: .public) action=emergency_stop")
        let requested = lane.requestEmergencyStop(name: physicalName, generation: generation)
        let stopped: Bool
        if requested {
            stopped = await lane.waitForEmergencyStop(
                name: physicalName, generation: generation,
                deadline: ContinuousClock.now.advanced(by: Self.emergencyStopCompletionDeadline))
        } else {
            stopped = false
        }
        let retired = await Self.value(within: removalDeadline, {
            await lane.retireEmergencyGeneration(
                name: physicalName, generation: generation, force: !stopped)
        })
        log.notice(
            "remove emergency_stop container=\(physicalName, privacy: .public) requested=\(requested, privacy: .public) stopped=\(stopped, privacy: .public) retired=\(retired == true, privacy: .public)")
        // The abandoned graceful remove may still finish on its own; this one finds the generation
        // gone, so it only has the clone left to delete.
        return await Self.value(
            within: removalDeadline, { await engine.remove(name: physicalName) }) ?? false
    }

    /// `operation`'s value, or nil once `seconds` pass. Unlike a task group, which waits for its
    /// children, this releases the caller at the deadline even if the operation never returns (the
    /// wedged guest call is not cancellable); the operation is left to finish or leak on its own.
    private static func value<T: Sendable>(
        within seconds: TimeInterval, _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let gate = DeadlineGate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: nil) }
            }
            Task {
                let value = await operation()
                if gate.claim() {
                    timer.cancel()
                    continuation.resume(returning: value)
                }
            }
        }
    }

    /// Stop and remove the session's container **and every throwaway box it created**. When
    /// `waitForActive` is true, first wait for any in-flight turn in that container to finish
    /// (graceful — used when sandboxing is turned off for a project); otherwise remove immediately
    /// (archive/delete). Returns the container name if it could NOT be removed, so the caller can
    /// warn the user; `nil` on success (including when no such container existed).
    ///
    /// The scratch boxes matter as much as the sandbox: agents are told to run builds and test
    /// suites in `linux_container` boxes, so a busy chat accumulates several multi-gigabyte rootfs
    /// clones under names this per-session name computation can't reach. They used to
    /// outlive every archive and delete, which is most of the disk a "cleaned up" chat left behind.
    @discardableResult
    public func teardown(_ session: SessionID, waitForActive: Bool = false) async -> String? {
        let name = naming.sessionContainer(for: session)
        if waitForActive { await waitUntilIdle(name) }
        cancelIdleTimer(name)
        pinned.remove(name)
        active[name] = nil
        idleTimeouts[name] = nil
        lastActivity[name] = nil
        let removed = await removeBounded(name)
        physicalNames[name] = nil
        readySteps[name] = nil
        // Snapshot before removing: `removeAgentContainer` mutates `physicalNames`.
        let prefix = naming.scratchPrefix(for: session)
        for scratch in physicalNames.keys.filter({ $0.hasPrefix(prefix) }).sorted() {
            if waitForActive { await waitUntilIdle(scratch) }
            await removeAgentContainer(name: scratch)
        }
        return removed ? nil : name
    }

    /// Stop and remove the shared primary control container(s) and clear their bookkeeping. Skips
    /// any container with a turn still in flight (so a sibling control session isn't yanked out)
    /// and any that doesn't exist. Sweeps every shared name — both the Claude and the split-out
    /// Codex container — so a session of either family is reaped. Per-session `teardown` can't
    /// reach these (it derives a per-session name), so AppStore calls this once the last
    /// control session is gone.
    public func teardownShared() async {
        for name in naming.allSharedControls {
            guard (active[name] ?? 0) == 0 else { continue }
            cancelIdleTimer(name)
            active[name] = nil
            idleTimeouts[name] = nil
            await removeBounded(name)
            physicalNames[name] = nil  // next creation re-randomizes
            readySteps[name] = nil
            await delegate?.sharedWorkspaceRemoved(name)  // the app releases the container-scoped approval server + socket
        }
    }

    /// Health of the shared control container(s), for the Control panel. Reports running /
    /// exists if *any* shared control container (Claude or the split-out Codex one) is up. Best-
    /// effort: a running probe (`exec true`) first — the common case — falling back to an existence
    /// check only when none is running.
    public func controlContainerStatus() async -> (exists: Bool, running: Bool) {
        var exists = false
        for name in naming.allSharedControls {
            let phys = physical(name)
            if await engine.isRunning(phys) { return (true, true) }
            if await engine.containerExists(phys) { exists = true }
        }
        return (exists, false)
    }

    /// The shared control containers that currently exist this run, in ``WorkspaceNaming``'s order,
    /// each with its **actual (randomized) name**. Only materialized containers appear. The app labels
    /// them for the Control panel (an app extension builds its rows from it).
    public func sharedControlInventory() async
        -> [(logicalName: String, physicalName: String, running: Bool)]
    {
        var out: [(logicalName: String, physicalName: String, running: Bool)] = []
        for logical in naming.allSharedControls {
            let phys = physical(logical)
            let running = await engine.isRunning(phys)
            var exists = running
            if !exists { exists = await engine.containerExists(phys) }
            guard exists else { continue }
            out.append((logical, phys, running))
        }
        return out
    }

    /// Every container materialized during this app run, including stopped clones retained for a
    /// later turn. This is the superset needed by Systems: shared boxes, per-session sandboxes, and
    /// session-owned `linux_container` scratch boxes all pass through `ensureRunning` and therefore
    /// have an entry here. Runtime checks fan out because one unresponsive guest must not serialize
    /// the whole sidebar.
    public func materializedContainers() async -> [WorkspaceInventoryEntry] {
        let candidates = physicalNames.map {
            (logicalName: $0.key, physicalName: $0.value)
        }
        let engine = self.engine
        return await withTaskGroup(of: WorkspaceInventoryEntry?.self) { group in
            for candidate in candidates {
                group.addTask {
                    let running = await engine.isRunning(candidate.physicalName)
                    let exists: Bool
                    if running {
                        exists = true
                    } else {
                        exists = await engine.containerExists(candidate.physicalName)
                    }
                    guard exists else { return nil }
                    return WorkspaceInventoryEntry(
                        logicalName: candidate.logicalName,
                        physicalName: candidate.physicalName,
                        running: running)
                }
            }

            var entries: [WorkspaceInventoryEntry] = []
            for await entry in group {
                if let entry { entries.append(entry) }
            }
            return entries.sorted { $0.logicalName < $1.logicalName }
        }
    }

    /// Each container probe gets this independent wall-clock budget. It is slightly larger than the
    /// engine's two-second-per-read statistics budget plus its CPU sampling interval.
    private static let controlUsagePerContainerDeadlineSeconds: TimeInterval = 4.5

    /// Live CPU/memory of the named containers, keyed by *logical* name, for the Control panel's
    /// per-container resource monitors. `logicalNames` defaults to the shared control containers;
    /// the panel passes every running row it lists — shared boxes, per-session sandboxes and
    /// `linux_container` scratch boxes — so they are all metered the same way. With Agent Lifecycle
    /// Protection on, each agent family runs in its own box with its own load, so one reading can't
    /// stand in for the rest — sample them all concurrently. Best-effort: a container that isn't
    /// running, fails, or exceeds its independent deadline is absent; AppStore preserves that
    /// distinction in UI state.
    public func controlContainerUsages(
        of logicalNames: Set<String>? = nil
    ) async -> [String: WorkspaceUsageSample] {
        let engine = self.engine
        let names = logicalNames.map { Array($0).sorted() } ?? naming.allSharedControls
        let targets = names.map { ($0, physical($0)) }
        return await withTaskGroup(of: (String, WorkspaceUsageSample?).self) { group in
            for (logicalName, physicalName) in targets {
                group.addTask {
                    let sample = await withCancellingTimeout(Self.controlUsagePerContainerDeadlineSeconds) {
                        await engine.sampleResourceUsage(name: physicalName)
                    }
                    return (logicalName, sample)
                }
            }

            var out: [String: WorkspaceUsageSample] = [:]
            for await (name, sample) in group {
                if let sample { out[name] = sample }
            }
            return out
        }
    }

    /// The shared engine's in-flight artifact download (kernel / init / image pull + unpack), for
    /// the Control panel's progress bar and the chat's delay hint. One engine backs every container,
    /// so this is a single, cheap read (no I/O); `nil` whenever everything is cached and nothing is
    /// downloading.
    public func controlDownloadProgress() async -> WorkspaceDownloadProgress? {
        await engine.currentDownloadProgress()
    }

    /// Post-mortem for an agent that exited 137/SIGKILL in container `name`: was the container
    /// itself taken down, did the kernel OOM-kill, or was it killed while healthy? Forwards to the
    /// runtime; pure lookup, no lifecycle effect. Best-effort. (The app reads it in its own shape
    /// through its own extension.)
    public func diagnoseExit(name: String) async -> WorkspaceExitDiagnosis {
        await engine.diagnoseKill(name: physical(name))
    }

    /// End-to-end probe of the container's control plane (loopback bridge → relayed socket → host
    /// approval server), run from inside the guest. Pure lookup, no lifecycle effect. Used by the
    /// spawn-stall watchdog to identify which hop is dead instead of guessing.
    public func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe {
        await engine.probeControlPlane(name: physical(name))
    }

    // MARK: - Phase-1 emergency replacement quorum

    /// Cross-session detectors call this to start independent probes. This API deliberately does
    /// not record ping or spawn evidence itself, so correlation cannot satisfy either quorum half.
    public func generationEvidence(_ evidence: ContainerGenerationEvidence) async {
        _ = await startEvidenceProbe(evidence)
    }

    /// Start (or join) the probe a piece of evidence calls for and hand back its in-flight result, so
    /// a caller that needs the answer (the cross-session silence verdict) can wait for it. `nil`
    /// when no probe can run for that generation.
    private func startEvidenceProbe(
        _ evidence: ContainerGenerationEvidence
    ) async -> Task<FreshChannelPingResult, Never>? {
        await startSpawnTimeoutObservationIfNeeded()
        switch evidence {
        case .crossSessionSilence(let containerName, let reportedGeneration):
            guard let generation = await emergencyGeneration(for: containerName),
                  reportedGeneration == nil || reportedGeneration == generation.generation
            else { return nil }
            let key = GenerationKey(containerName: containerName, generation: generation)
            log.notice(
                "quorum probe_trigger source=cross_session_silence container=\(containerName, privacy: .public) generation=\(generation.generation, privacy: .public)")
            return startFreshChannelProbe(for: key)
        }
    }

    private func startSpawnTimeoutObservationIfNeeded() async {
        guard !observingSpawnTimeouts else { return }
        observingSpawnTimeouts = true
        // Unexpected VM stops are subscribed at the same first use: both feed recovery, and the
        // subscription is in place before the first start can publish one.
        if let lane = emergencyLane {
            let stops = await lane.unexpectedStops()
            Task { [weak self] in
                for await event in stops {
                    await self?.vmStoppedUnexpectedly(event)
                }
            }
        }
        guard let spawnTimeouts else { return }
        let stream = await spawnTimeouts.spawnTimeouts()
        Task { [weak self] in
            for await event in stream {
                await self?.recordSpawnTimeout(event)
            }
        }
    }

    /// The engine's independent recovery lane, when it has one (the Apple-containerization engine
    /// does; the wslc engine does not, and the quorum never fires for it).
    private var emergencyLane: (any ContainerEmergencyLane)? { engine as? any ContainerEmergencyLane }

    private func emergencyGeneration(for logicalName: String) async -> ContainerEmergencyGeneration? {
        guard let engine = emergencyLane else { return nil }
        return engine.emergencyGeneration(name: physical(logicalName))
    }

    /// The engine has already retired a generation whose VM stopped on its own (the hypervisor
    /// crashed, or the guest powered off or panicked). Unlike the quorum below there is nothing to
    /// correlate or confirm and nothing to stop: tell every run attached to that generation that its
    /// turn was interrupted and is safe to retry, drop the generation's health state, and
    /// acknowledge so the engine releases the dead VM's held process exits. Nothing is restarted
    /// here; the next turn's `ensureRunning` starts a fresh VM.
    func vmStoppedUnexpectedly(_ event: ContainerVMStopEvent) async {
        defer { event.acknowledge() }
        let logical = physicalNames.first { $0.value == event.containerName }?.key
            ?? event.containerName
        let key = GenerationKey(containerName: logical, generation: event.generation)
        // Late lease exhaustions, spawn timeouts and probes for the dead generation are ignored.
        retiringGenerations.insert(key)
        let runs = attachedRuns.removeValue(forKey: key).map { Array($0.values) } ?? []
        leaseExhaustions[key] = nil
        silenceSuspectGenerations.remove(key)
        silenceIncidentWindows[key] = nil
        silenceIncidentPhases[key] = nil
        silenceProbedHealthyRuns[key] = nil
        for run in runs { silenceLongBoundTasks.removeValue(forKey: run.id)?.cancel() }
        silenceOutcomeDeliveredRuns[key] = nil
        interimQuorum[key] = nil
        log.fault(
            "generation_health event=vm_stopped_unexpectedly container=\(logical, privacy: .public) physical=\(event.containerName, privacy: .public) generation=\(event.generation.generation, privacy: .public) attached_sessions=\(runs.count, privacy: .public) reason=\(event.reason, privacy: .public)")
        guard !runs.isEmpty else { return }

        let message = Self.unexpectedStopMessage(reason: event.reason, attachedSessions: runs.count)
        let barrier = ContainerOutcomeDeliveryBarrier(count: runs.count)
        let deliveries = runs.map { run in
            Task {
                await run.deliverRestartOutcome(ContainerRestartOutcome(
                    containerName: logical, generation: event.generation.generation,
                    handleID: event.generation.handleID, registrationID: run.id,
                    activityEpoch: nil, message: message))
                barrier.acknowledge()
            }
        }
        let deadline = ContinuousClock.now.advanced(by: Self.unexpectedStopDeliveryDeadline)
        if !(await barrier.wait(until: deadline)) {
            deliveries.forEach { $0.cancel() }
            log.error(
                "vm_stopped_unexpectedly outcome_delivery deadline container=\(logical, privacy: .public) generation=\(event.generation.generation, privacy: .public)")
        }
    }

    /// Inside the engine's hold on the dead generation's process exits (5 s in the Darwin engine),
    /// so the acknowledgment normally lands before a held exit is released.
    nonisolated static let unexpectedStopDeliveryDeadline: Duration = .seconds(3)

    /// What an interrupted run shows when its container VM stopped on its own.
    public nonisolated static func unexpectedStopMessage(reason: String, attachedSessions: Int) -> String {
        let scope = attachedSessions > 1
            ? "every session running in it (\(attachedSessions)) was interrupted"
            : "this turn was interrupted"
        return "The sandbox container's VM stopped unexpectedly, so \(scope). This turn is safe to "
            + "retry: the container is recreated on the next message. (\(reason))"
    }

    private func recordSpawnTimeout(_ event: ContainerSpawnTimeoutEvent) async {
        guard let reportedGeneration = event.generation,
              let generation = await emergencyGeneration(for: event.containerName),
              generation.generation == reportedGeneration
        else {
            log.info(
                "quorum spawn_timeout ignored=unresolved_or_stale container=\(event.containerName, privacy: .public) attempt=\(event.attemptID.uuidString, privacy: .public)")
            return
        }
        let key = GenerationKey(containerName: event.containerName, generation: generation)
        guard !retiringGenerations.contains(key) else { return }
        var state = interimQuorum[key] ?? InterimQuorumState()
        let cutoff = event.occurredAt.addingTimeInterval(-Self.emergencyEvidenceWindow)
        state.spawnTimeouts = state.spawnTimeouts.filter { $0.value >= cutoff }
        state.spawnTimeouts[event.attemptID] = event.occurredAt
        interimQuorum[key] = state
        log.error(
            "quorum spawn_timeout container=\(event.containerName, privacy: .public) generation=\(reportedGeneration, privacy: .public) attempt=\(event.attemptID.uuidString, privacy: .public) phase=\(event.phase, privacy: .public) distinct_attempts=\(state.spawnTimeouts.count, privacy: .public)")
        await evaluateInterimQuorum(for: key, quorumObservedAt: event.occurredAt)
        startFreshChannelProbe(for: key)
    }

    /// Start the fresh-channel probe for a generation, or join the one already in flight. The
    /// returned task settles with the probe's final answer: responsive on any attempt, stale, or the
    /// last failure once every attempt failed. `nil` when no probe can run.
    @discardableResult
    private func startFreshChannelProbe(
        for key: GenerationKey
    ) -> Task<FreshChannelPingResult, Never>? {
        guard !retiringGenerations.contains(key) else { return nil }
        if freshProbeInFlight.contains(key) { return freshProbeTasks[key] }
        guard let engine = emergencyLane else { return nil }
        freshProbeInFlight.insert(key)
        let physicalName = physical(key.containerName)
        let task = Task { [weak self] () -> FreshChannelPingResult in
            var lastFailure = "fresh channel probe did not run"
            for attempt in 1...Self.emergencyFreshPingFailureQuorum {
                let deadline = ContinuousClock.now.advanced(by: Self.emergencyFreshPingDeadline)
                let result = await withCancellingTimeout(until: deadline) {
                    await engine.freshChannelPing(
                        name: physicalName, generation: key.generation,
                        deadline: Self.emergencyFreshPingDeadline)
                } ?? .failed("fresh channel probe exceeded its absolute dial/RPC/close deadline")
                switch result {
                case .responsive:
                    await self?.recordFreshChannelPingSuccess(for: key, attempt: attempt)
                    await self?.finishFreshChannelProbe(for: key)
                    return .responsive
                case .staleGeneration:
                    await self?.finishFreshChannelProbe(for: key)
                    return .staleGeneration
                case .failed(let detail):
                    lastFailure = detail
                    await self?.recordFreshChannelPingFailure(
                        for: key, attempt: attempt, detail: detail)
                }
                if attempt < Self.emergencyFreshPingFailureQuorum {
                    try? await Task.sleep(nanoseconds: Self.emergencyFreshPingSpacingNanos)
                }
            }
            await self?.finishFreshChannelProbe(for: key)
            return .failed(lastFailure)
        }
        freshProbeTasks[key] = task
        return task
    }

    private func recordFreshChannelPingSuccess(for key: GenerationKey, attempt: Int) {
        guard !retiringGenerations.contains(key) else { return }
        var state = interimQuorum[key] ?? InterimQuorumState()
        state.consecutivePingFailures = 0
        interimQuorum[key] = state
        log.info(
            "quorum fresh_ping responsive container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attempt=\(attempt, privacy: .public)")
    }

    private func recordFreshChannelPingFailure(
        for key: GenerationKey, attempt: Int, detail: String
    ) async {
        guard !retiringGenerations.contains(key) else { return }
        var state = interimQuorum[key] ?? InterimQuorumState()
        state.consecutivePingFailures += 1
        interimQuorum[key] = state
        log.error(
            "quorum fresh_ping failed container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attempt=\(attempt, privacy: .public) consecutive=\(state.consecutivePingFailures, privacy: .public) detail=\(detail, privacy: .public)")
        await evaluateInterimQuorum(for: key, quorumObservedAt: Date())
    }

    private func finishFreshChannelProbe(for key: GenerationKey) {
        freshProbeInFlight.remove(key)
        freshProbeTasks[key] = nil
    }

    private func evaluateInterimQuorum(for key: GenerationKey, quorumObservedAt: Date) async {
        guard !replacementInFlight.contains(key), !retiringGenerations.contains(key),
              var state = interimQuorum[key]
        else { return }
        let cutoff = Date().addingTimeInterval(-Self.emergencyEvidenceWindow)
        state.spawnTimeouts = state.spawnTimeouts.filter { $0.value >= cutoff }
        interimQuorum[key] = state
        guard state.consecutivePingFailures >= Self.emergencyFreshPingFailureQuorum,
              state.spawnTimeouts.count >= Self.emergencySpawnTimeoutQuorum
        else { return }

        // Revalidate after both independently accumulated halves. An old generation can settle a
        // late probe after a normal restart; its handle UUID must never authorize replacement.
        guard await emergencyGeneration(for: key.containerName) == key.generation else { return }
        guard let refreshed = interimQuorum[key],
              refreshed.consecutivePingFailures >= Self.emergencyFreshPingFailureQuorum,
              refreshed.spawnTimeouts.values.filter({ $0 >= cutoff }).count
                >= Self.emergencySpawnTimeoutQuorum
        else { return }

        let now = Date()
        let rateCutoff = now.addingTimeInterval(-Self.automaticReplacementWindow)
        var history = (automaticReplacementHistory[key.containerName] ?? []).filter {
            $0 >= rateCutoff
        }
        guard history.count < Self.automaticReplacementLimit else {
            automaticReplacementHistory[key.containerName] = history
            log.error(
                "quorum replacement rate_limited container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) recent=\(history.count, privacy: .public)")
            return
        }
        history.append(now)
        automaticReplacementHistory[key.containerName] = history

        replacementInFlight.insert(key)
        retiringGenerations.insert(key)
        admissionFrozen[key.containerName] = key.generation
        let runs = attachedRuns.removeValue(forKey: key).map { Array($0.values) } ?? []
        log.fault(
            "quorum replacement decided container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attached_sessions=\(runs.count, privacy: .public) ping_failures=\(refreshed.consecutivePingFailures, privacy: .public) spawn_timeouts=\(refreshed.spawnTimeouts.count, privacy: .public)")

        let physicalName = physical(key.containerName)
        guard let containerEngine = emergencyLane else {
            replacementInFlight.remove(key)
            admissionFrozen[key.containerName] = nil
            return
        }
        let stopRequestDeadline = ContinuousClock.now.advanced(
            by: Self.emergencyStopRequestDeadline)
        let log = self.log
        let task = Task { [weak self] in
            let deliveryBarrier = ContainerOutcomeDeliveryBarrier(count: runs.count)
            let deliveryTasks = runs.map { run in
                Task {
                    let outcome = ContainerRestartOutcome(
                        containerName: key.containerName,
                        generation: key.generation.generation,
                        handleID: key.generation.handleID,
                        registrationID: run.id,
                        activityEpoch: nil,
                        message: "Container restarted after health failure. This turn was interrupted and is safe to retry.")
                    await run.deliverRestartOutcome(outcome)
                    deliveryBarrier.acknowledge()
                }
            }
            let acknowledged = await deliveryBarrier.wait(until: stopRequestDeadline)
            if !acknowledged {
                deliveryTasks.forEach { $0.cancel() }
                log.fault(
                    "quorum outcome_delivery deadline container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) elapsed_since_evidence=\(Date().timeIntervalSince(quorumObservedAt), privacy: .public) action=request_emergency_stop")
            }
            let requested = containerEngine.requestEmergencyStop(
                name: physicalName, generation: key.generation)
            let stopped: Bool
            if requested {
                let stopCompletionDeadline = ContinuousClock.now.advanced(
                    by: Self.emergencyStopCompletionDeadline)
                stopped = await containerEngine.waitForEmergencyStop(
                    name: physicalName, generation: key.generation,
                    deadline: stopCompletionDeadline)
            } else {
                stopped = false
            }
            if requested && !stopped {
                log.fault(
                    "quorum emergency_stop completion_timeout container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) action=force_retire_and_replace")
            }
            let retired: Bool
            if requested {
                retired = await containerEngine.retireEmergencyGeneration(
                    name: physicalName, generation: key.generation, force: !stopped)
            } else {
                retired = false
            }
            let restarted: Bool
            if retired {
                restarted = await containerEngine.restart(name: physicalName)
            } else {
                restarted = false
            }
            await self?.finishEmergencyReplacement(for: key, requested: requested, restarted: restarted)
        }
        pendingLifecycle[key.containerName] = task
    }

    private func finishEmergencyReplacement(
        for key: GenerationKey, requested: Bool, restarted: Bool
    ) {
        replacementInFlight.remove(key)
        freshProbeInFlight.remove(key)
        interimQuorum[key] = nil
        if admissionFrozen[key.containerName] == key.generation {
            admissionFrozen[key.containerName] = nil
        }
        log.notice(
            "quorum replacement finished container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) emergency_requested=\(requested, privacy: .public) replacement_started=\(restarted, privacy: .public)")
    }

    /// Recover a container whose control plane was probed dead — WITHOUT ever killing a live
    /// session. The old behavior restarted the container immediately, which SIGKILLed every other
    /// session's agent mid-turn (a mass 137); a single false-positive probe under load turned one
    /// slow spawn into a whole-box massacre. This version:
    ///
    ///   1. **Dedups** — concurrent stall reports from several starving sessions collapse into one
    ///      queued recovery.
    ///   2. **Waits until the container is idle** (no turn in flight). If the plane is truly dead,
    ///      every session stalls out and settles within its own watchdog window, so idleness
    ///      arrives quickly; if it was a false alarm, the other sessions keep working and are never
    ///      touched. Gives up (rather than kills) if the box never goes idle within the cap —
    ///      sessions still making progress are proof the plane isn't dead.
    ///   3. **Re-probes before acting** (with retries spaced past the in-guest bridge supervisor's
    ///      1s restart gap): a plane that answers now — it was momentarily slow, or the supervised
    ///      bridge already self-healed — cancels the restart entirely.
    ///
    /// Only a container that is idle AND still dead after all of that is restarted, and the restart
    /// is registered as the exclusive lifecycle op so a turn arriving mid-restart queues behind it
    /// and gets the fresh container. Callers still gate the *request* on a failed
    /// ``probeControlPlane(name:)``, never on a bare stall.
    public func requestControlPlaneRecovery(name: String) async {
        guard !recoveryPending.contains(name) else { return }
        recoveryPending.insert(name)
        defer { recoveryPending.remove(name) }

        await waitUntilIdle(name)
        guard (active[name] ?? 0) == 0 else { return }  // never idle: sessions are alive — no restart
        let phys = physical(name)
        // Idle-stopped or removed while we waited: the next `ensureRunning` boots a fresh VM (fresh
        // bridge, fresh relay) anyway — that IS the recovery, nothing left to do.
        guard await engine.isRunning(phys) else { return }

        // Confirm the plane is still dead now that the box is drained. Any responsive probe —
        // including one after a retry — means slowness, not death: skip the restart.
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 2_500_000_000) }
            if case .responsive = await engine.probeControlPlane(name: phys) { return }
            // A turn may have started while we probed; its agent is live — abort, don't kill it.
            guard (active[name] ?? 0) == 0 else { return }
        }
        guard await engine.isRunning(phys) else { return }  // stopped during the probes — recovered

        let engine = self.engine
        // Final synchronous check: the `isRunning` await above is a suspension a turn could start
        // during. From here to the registration inside `runExclusiveLifecycle` there is no further
        // suspension (same-actor call), so a turn arriving later bumps `active` and joins the
        // restart instead of racing it.
        guard (active[name] ?? 0) == 0 else { return }
        await runExclusiveLifecycle(name) {
            await engine.restart(name: phys)
        }
    }

    /// Recover the shared sandbox DNS/NAT service after a provider reports a concrete resolver
    /// failure (`getaddrinfo` / `EAI_AGAIN`). Unlike control-plane recovery, restarting only the
    /// affected container cannot help: every container points at the same vmnet gateway DNS proxy,
    /// and the engine.s `restart` intentionally reuses that network object.
    ///
    /// The recovery is deliberately conservative:
    ///
    ///   1. Deduplicate reports globally.
    ///   2. Drain *all* managed turns, because rebuilding shared networking stops every attached VM.
    ///   3. Re-resolve from the affected guest; a responsive lookup means the host path transition
    ///      healed naturally and cancels the reset.
    ///   4. Register one global lifecycle barrier, chained after already-committed per-container
    ///      stops/restarts. A turn arriving after registration waits and starts on the fresh network.
    ///
    /// If any turn remains live for the safety window, do nothing rather than kill useful work.
    public func requestNetworkRecovery(name: String, hostname: String) async {
        guard !networkRecoveryPending else { return }
        networkRecoveryPending = true
        defer { networkRecoveryPending = false }

        await waitUntilAllIdle()
        guard allContainersIdle else { return }

        let phys = physical(name)
        if await engine.isRunning(phys) {
            if case .responsive = await engine.probeDNS(name: phys, hostname: hostname) { return }
            // The probe awaits outside this actor. A turn may have started in the meantime; never
            // stop its VM. If it already finished, resetting now remains safe.
            guard allContainersIdle else { return }
        }

        let engine = self.engine
        // Snapshot lifecycle work registered before this global reset. No suspension occurs from
        // the final idle check through publishing `pendingGlobalLifecycle`, so a later turn must see
        // the barrier, while an earlier turn would already make the check fail.
        guard allContainersIdle else { return }
        let priorGlobal = pendingGlobalLifecycle
        let priorPerContainer = Array(pendingLifecycle.values)
        let task = Task {
            await priorGlobal?.value
            for prior in priorPerContainer { await prior.value }
            await engine.resetNetwork()
        }
        pendingGlobalLifecycle = task
        await task.value
        // As with `pendingLifecycle`, retaining the completed task is intentional: later joins are
        // immediate, and keeping it avoids an actor-reentrancy race while this method unwinds.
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

    private var allContainersIdle: Bool {
        !active.values.contains(where: { $0 > 0 })
    }

    /// Shared networking cannot be replaced one container at a time, so wait for the manager-wide
    /// active count to drain. Same 10-minute safety cap as per-container recovery.
    private func waitUntilAllIdle() async {
        let pollNanos: UInt64 = 200_000_000
        let maxPolls = 3_000
        var polls = 0
        while !allContainersIdle && polls < maxPolls {
            try? await Task.sleep(nanoseconds: pollNanos)
            polls += 1
        }
    }

    /// On app launch, reconcile on-disk container artifacts. Daemonless: no VM survives the app
    /// process, so there are no live orphans to kill — this is on-disk GC. It keeps only the active
    /// sessions' rootfs clones and drops everything else, including the shared control containers'
    /// clones (so they rebuild fresh on next use, picking up the current bind-mount paths) and image
    /// caches superseded by a bundled-image bump.
    public func reconcile(activeSessions: [SessionID]) async {
        let keep = Set(activeSessions.map { naming.sessionContainer(for: $0) })
        // No `keepPrefixes` here on purpose: a fresh process has no live guests, so the scratch
        // boxes are pure disk and their owners can recreate them on demand. Launch is the one moment
        // we can reclaim them without risking a box a running agent still expects.
        await engine.reconcileDisk(keep: WorkspaceKeepSet(names: keep))
        agentContainerSpecs.removeAll()
    }

    /// Periodic in-session disk reclamation — the running-app counterpart to the launch-time
    /// ``reconcile(activeSessions:)``, which is otherwise the *only* thing that ever deletes a rootfs
    /// clone that teardown missed. Without it a Mac left open for a week reclaims nothing.
    ///
    /// `keepSessions` are the chats whose sandbox clone is still worth its disk (the caller decides:
    /// unarchived, in a live project, recently touched or mid-turn). Everything else this channel
    /// owns goes. Scratch boxes are handled first and separately, because they have their own, much
    /// shorter clock: a box quiet for `scratchIdleRetention` is dropped even while its chat stays —
    /// it's a throwaway build environment, and the agent recreates it in seconds. `nil` retention is
    /// the Settings "Never" choice and keeps every scratch box its chat still owns.
    ///
    /// Busy and background-wait-pinned containers are kept regardless of their chat's state, and the
    /// engine independently refuses to delete anything live (``WorkspaceEngine/reconcileDisk(keep:)``), so a
    /// wrong keep-list here can waste a rebuild but can never corrupt a running guest.
    public func reclaimIdleClones(
        keepSessions: [SessionID], scratchIdleRetention: TimeInterval?
    ) async {
        let keepPrefixes = Set(keepSessions.map { naming.scratchPrefix(for: $0) })
        let cutoff = scratchIdleRetention.map { Date().addingTimeInterval(-$0) }
        let scratch = physicalNames.keys
            .filter { $0.hasPrefix(naming.scratchNamePrefix) }.sorted()
        for name in scratch {
            guard (active[name] ?? 0) == 0, !pinned.contains(name) else { continue }
            let ownerKept = keepPrefixes.contains(where: name.hasPrefix)
            let quiet = cutoff.map { (lastActivity[name] ?? .distantPast) < $0 } ?? false
            guard !ownerKept || quiet else { continue }
            await removeAgentContainer(name: name)
        }

        var keepNames = Set(keepSessions.map { physical(naming.sessionContainer(for: $0)) })
        // The shared control boxes are ref-counted across every control chat and rebuilt only on an
        // explicit "recreate" — unlike at launch, dropping one here would yank it out from under
        // whatever chats are using it.
        keepNames.formUnion(naming.allSharedControls.map { physical($0) })
        keepNames.formUnion(active.filter { $0.value > 0 }.keys.map { physical($0) })
        keepNames.formUnion(pinned.map { physical($0) })
        await engine.reconcileDisk(
            keep: WorkspaceKeepSet(
                names: keepNames,
                // Scratch clones a *kept* chat owns but this process has no record of — created
                // before the last restart. They're not in `physicalNames`, so nothing above can
                // name them.
                prefixes: keepPrefixes))
    }

    /// Force a fresh shared control sandbox: stop and remove the shared container and
    /// delete the bundled default image, so the next control session rebuilds the image from the
    /// current Dockerfile and recreates the container. Unconditional (ignores the busy ref-count)
    /// — it's a deliberate "rebuild now" from Settings; a control session mid-turn will have its
    /// container yanked and must retry. Returns once teardown + image delete complete.
    public func recreateShared() async {
        for name in naming.allSharedControls {
            cancelIdleTimer(name)
            active[name] = nil
            idleTimeouts[name] = nil
            await engine.remove(name: physical(name))
            physicalNames[name] = nil  // force a fresh random name on the next creation
            readySteps[name] = nil
            await delegate?.sharedWorkspaceRemoved(name)  // the app releases the container-scoped approval server + socket
        }
        await engine.removeDefaultRootfs()
    }

    /// Restart the shared control container(s) in place to reclaim the VM memory the guest holds
    /// onto while running (freed pages aren't returned to the host until the VM is torn down). Keeps
    /// the cached rootfs and the per-container instrumentation (the engine reuses the existing rootfs
    /// clone and skips re-seeding), so it's much lighter than `recreateShared`. Skips any container
    /// with a turn in flight, so live work isn't
    /// yanked — the user can retry once it's idle. Re-arms nothing; the next turn's `ensureRunning`
    /// takes over the idle bookkeeping.
    public func restartShared() async {
        for name in naming.allSharedControls {
            guard (active[name] ?? 0) == 0 else { continue }
            cancelIdleTimer(name)
            let engine = self.engine
            let phys = physical(name)
            // Through the lifecycle lock, like the idle stop: a turn starting mid-restart joins it
            // and recreates after, rather than being handed the container being torn down.
            await runExclusiveLifecycle(name) {
                await engine.restart(name: phys)  // same name — reuses the clone
            }
        }
    }

    /// Hold a **live** container busy for a maintenance action run against it from outside this
    /// actor (the app's in-place agent-CLI update): returns its physical name with the idle timer
    /// cancelled and the busy ref-count bumped, or `nil` (and no effect) when it isn't running. Pair
    /// with ``endMaintenance(_:)``, which re-arms the idle timer like a finished turn.
    public func beginMaintenance(_ name: String) async -> String? {
        let phys = physical(name)
        guard await engine.isRunning(phys) else { return nil }
        cancelIdleTimer(name)
        active[name, default: 0] += 1
        return phys
    }

    /// End a ``beginMaintenance(_:)`` hold.
    public func endMaintenance(_ name: String) {
        finishBookkeeping(name)
    }

    /// Whether the registry serves a newer sandbox base image than the one currently unpacked (the
    /// asset auto-update check), compared cheaply by manifest digest. Forwards to the engine; no
    /// lifecycle effect and never re-pulls — the caller applies an available update via
    /// ``recreateShared``.
    public func checkImageUpdate() async -> WorkspaceImageUpdateStatus {
        await engine.checkDefaultImageUpdate()
    }

    /// Download the sandbox base image now if it isn't cached yet — the app's on-launch
    /// first-install fetch, so a new install is ready to run control sessions instead of
    /// making the first chat wait out a multi-GB pull. A no-op once the image is on disk; progress
    /// surfaces through ``controlDownloadProgress``.
    public func prefetchImage() async {
        await engine.prefetchDefaultImage()
    }

    /// Force an immediate memory-reclaim (balloon) pass across all live containers instead of
    /// waiting for the autoballoon loop's next tick. A no-op for any container whose policy is disabled.
    public func reclaimMemoryNow() async {
        await engine.reclaimMemoryNow()
    }

    /// The pre-container host gateway, where the engine has one (the Windows wslc session's
    /// WSL-facing address; `nil` on macOS, whose gateway is per-container). Backends use it to
    /// bind the approval server before `ensureRunning` (docs/WINDOWS_PORT.md §5).
    public func sessionHostGateway() async throws -> String? {
        try await engine.sessionHostGateway()
    }

    // MARK: - Idle timer

    private func armIdleTimer(_ name: String) {
        cancelIdleTimer(name)
        // Pinned for a background wait — suppress idle-stop entirely until released.
        guard !pinned.contains(name) else { return }
        let timeout = idleTimeouts[name] ?? policySource().lifecycle.defaultIdleTimeout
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
        let engine = self.engine
        let phys = physical(name)
        // Registered (not awaited raw) so a turn arriving mid-stop joins it and recreates after,
        // instead of racing the engine actor and getting the doomed live container handed back.
        // No suspension between the `active` check above and this registration (see the invariant
        // on `runExclusiveLifecycle`).
        await runExclusiveLifecycle(name) {
            await engine.stop(name: phys)  // keep the mapping — idle-restart reuses the clone
        }
    }
}

/// One-shot guard for ``ContainerWorkspaceManager/value(within:_:)``: whichever of the operation and
/// the timer claims first resumes the continuation; the other is dropped.
private final class DeadlineGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

import Foundation
import HydrangeaCore
#if canImport(os)
import os
#endif

private let containerHealthLog = Logger(subsystem: "com.nucleic", category: "container.health")

/// Identity of one live VM generation's retained emergency lane. `handleID` keeps identities
/// unique even when a newly allocated `LinuxContainer` restarts its public counter at zero.
struct ContainerEmergencyGeneration: Sendable, Hashable {
    let generation: UInt64
    let handleID: UUID
}

/// Opaque token for one run attached to an exact retained VM generation.
struct ContainerAttachedRunRegistration: Sendable, Hashable {
    let id: UUID
    let containerName: String
    let generation: ContainerEmergencyGeneration
}

/// Generation-scoped, retryable outcome delivered before an automatic emergency replacement.
struct ContainerRestartOutcome: Sendable {
    let containerName: String
    let generation: UInt64
    let handleID: UUID
    let registrationID: UUID
    let activityEpoch: UInt64?
    let message: String
}

/// The four transport/control milestones published by an attached container turn. Timestamps use
/// `DispatchTime` uptime nanoseconds so wall-clock changes cannot manufacture or hide silence.
enum ContainerTurnActivityKind: String, Sendable {
    case rawOutput
    case decodedEvent
    case pendingControl
    case modelStreamOpen
}

/// Diagnostic snapshot captured when one expected-activity lease expires. `expectedActivity`
/// identifies what should have progressed; `lastEvent` identifies what actually progressed last.
struct ContainerTurnActivityRecord: Sendable {
    let activityEpoch: UInt64
    let rawOutputAtNanos: UInt64?
    let decodedEventAtNanos: UInt64?
    let pendingControlAtNanos: UInt64?
    let modelStreamOpenAtNanos: UInt64?
    let lastEvent: ContainerTurnActivityKind
    let expectedActivity: ContainerTurnActivityKind
    let silenceOnsetNanos: UInt64
    let leaseExhaustedAtNanos: UInt64
}

/// Evidence sources which may request independent probes but cannot directly satisfy D4's quorum.
/// The Phase-1 cross-session correlator calls ``ContainerManager/generationEvidence(_:)``.
enum ContainerGenerationEvidence: Sendable {
    case crossSessionSilence(containerName: String, generation: UInt64?)
}

private enum CancellingTimeoutResult<Value: Sendable>: Sendable {
    case value(Value?)
    case timedOut
}

/// Structured timeout for cancellable boundary work. Unlike the AFM timeout helper, this cancels
/// the losing child and does not return until cancellation/deadline handling has ended that child.
func withCancellingTimeout<Value: Sendable>(
    until deadline: ContinuousClock.Instant,
    operation: @escaping @Sendable () async -> Value?
) async -> Value? {
    await withTaskGroup(of: CancellingTimeoutResult<Value>.self) { group in
        group.addTask { .value(await operation()) }
        group.addTask {
            try? await ContinuousClock().sleep(until: deadline)
            return .timedOut
        }
        let first = await group.next() ?? .timedOut
        group.cancelAll()
        switch first {
        case .value(let value): return value
        case .timedOut: return nil
        }
    }
}

func withCancellingTimeout<Value: Sendable>(
    _ seconds: TimeInterval,
    operation: @escaping @Sendable () async -> Value?
) async -> Value? {
    guard seconds > 0 else { return await operation() }
    let nanos = Int64(min(seconds * 1_000_000_000, Double(Int64.max)))
    return await withCancellingTimeout(
        until: ContinuousClock.now.advanced(by: .nanoseconds(nanos)), operation: operation)
}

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

/// App-level coordinator for per-session sandbox containers (injected like
/// `GitWorktreeManager`). Owns the lifecycle the `ContainerEngine` is too low-level to
/// track: keeping one long-lived container per session, an idle timer that stops it after
/// inactivity, teardown on session end, and on-disk reconciliation on launch.
///
/// Activity is reference-counted: `ensureRunning` (called at the start of every turn)
/// marks the container busy and disarms the idle timer; `finished` marks the turn done and
/// re-arms it. The container is only stopped when no turn is in flight, so a single
/// long-running turn is never killed mid-flight.
public actor ContainerManager {
    // D2 Phase-1 error-surfacing policy. These values are named and intentionally tunable here.
    nonisolated static let crossSessionSilenceQuorum = 3
    nonisolated static let crossSessionSilenceWindowNanos: UInt64 = 10_000_000_000

    // D4 Phase-1 interim protocol. All policy values are named and intentionally tunable here.
    nonisolated static let emergencyFreshPingFailureQuorum = 3
    nonisolated static let emergencyFreshPingDeadline: Duration = .seconds(2)
    nonisolated static let emergencyFreshPingSpacingNanos: UInt64 = 1_000_000_000
    nonisolated static let emergencySpawnTimeoutQuorum = 2
    nonisolated static let emergencyEvidenceWindow: TimeInterval = 30
    nonisolated static let emergencyStopRequestDeadline: Duration = .seconds(15)
    nonisolated static let emergencyStopCompletionDeadline: Duration = .seconds(5)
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

    private var attachedRuns: [GenerationKey: [UUID: AttachedRun]] = [:]
    private var leaseExhaustions: [GenerationKey: [UUID: LeaseExhaustion]] = [:]
    private var silenceSuspectGenerations: Set<GenerationKey> = []
    private var silenceIncidentWindows: [GenerationKey: ClosedRange<UInt64>] = [:]
    private var silenceOutcomeDeliveredRuns: [GenerationKey: Set<UUID>] = [:]
    private var interimQuorum: [GenerationKey: InterimQuorumState] = [:]
    private var freshProbeInFlight: Set<GenerationKey> = []
    private var replacementInFlight: Set<GenerationKey> = []
    private var retiringGenerations: Set<GenerationKey> = []
    private var admissionFrozen: [String: ContainerEmergencyGeneration] = [:]
    private var automaticReplacementHistory: [String: [Date]] = [:]
    private var observingSpawnTimeouts = false

    /// The sandbox **mechanism** this policy actor drives: the Apple-containerization
    /// `ContainerEngine` on macOS, the wslc broker engine on Windows (docs/WINDOWS_PORT.md §3.1).
    private let engine: any SandboxEngine

    /// Where the engine keeps its clones, caches and image store — nil for an engine with no local
    /// store. Exposed so the manual reclamation pass can report the bytes it actually freed.
    public nonisolated var sandboxStorageRoot: URL? { engine.localStorageRoot }

    /// Live per-container bookkeeping, keyed by **logical** container name (the stable name in this
    /// type's public API — `containerName(for:)` / `sharedContainerName(for:split:)`).
    private var active: [String: Int] = [:]              // in-flight turn count
    private var idleTimeouts: [String: TimeInterval] = [:]
    private var idleTimers: [String: Task<Void, Never>] = [:]
    /// Container names pinned alive because their session is in a **background wait** — it armed a
    /// `nucleic_monitor` and ended the turn to be re-invoked when the watch fires. While pinned, the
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

    /// Logical names whose container already has `cloudflared` installed this run — so the
    /// "SSH over cloudflared" install costs one guest exec per container, not one per turn. Dropped
    /// alongside ``physicalNames`` on teardown/recreate, which is exactly when the guest filesystem
    /// holding the binary goes away (an idle stop or in-place restart keeps the rootfs clone, and
    /// with it the install).
    private var cloudflaredInstalled: Set<String> = []

    /// When each logical container last had a turn start or end in it. Only the throwaway
    /// `linux_container` boxes consult it (``reclaimIdleClones(keepSessions:scratchIdleRetention:)``
    /// deletes the clone of one that's been quiet past the retention window) — a session's own
    /// sandbox is kept or dropped by its chat's state instead, which is a better signal than the last
    /// exec. Entries die with the container's other bookkeeping.
    private var lastActivity: [String: Date] = [:]

    /// Invoked with a shared control container's **logical** name the moment that container is
    /// *permanently* removed (``teardownShared()`` / ``recreateShared()``), so the owner can release
    /// the container-scoped approval server and its control socket. Idle-stop / restart deliberately do
    /// NOT fire it: the long-lived server is meant to survive those, and the reconnecting session's
    /// `MCPApprovalServer.start(unixSocketPath:)` re-validates the socket, so tearing it down there
    /// would be pure churn. Nil in tests / host-only setups.
    private let onSharedContainerRemoved: (@Sendable (String) async -> Void)?

    #if canImport(Containerization)
    public init(
        engine: any SandboxEngine = ContainerEngine(),
        onSharedContainerRemoved: (@Sendable (String) async -> Void)? = nil
    ) {
        self.engine = engine
        self.onSharedContainerRemoved = onSharedContainerRemoved
    }
    #else
    // Windows has no defaultable engine yet: hostd injects the wslc broker engine explicitly
    // once `Container/Windows/WslcContainerEngine.swift` lands (docs/WINDOWS_PORT.md §3.2).
    public init(
        engine: any SandboxEngine,
        onSharedContainerRemoved: (@Sendable (String) async -> Void)? = nil
    ) {
        self.engine = engine
        self.onSharedContainerRemoved = onSharedContainerRemoved
    }
    #endif

    /// Per-channel suffix appended to every container name on non-release builds, so several
    /// installed Nucleic builds (release + beta + local dev, etc.) running against the **shared**
    /// on-disk container store (`ContainerEngine.defaultStorageRoot`) don't collide on their
    /// per-container rootfs clones. Empty for the stable release; `-canary` / `-beta` / `-rc` /
    /// `-local` for the non-release channels. Baked in at build time from the `NUCLEIC_CHANNEL` define
    /// (mirrors NucleicApp's `BuildChannel`); NucleicCore is compiled with that define — see Package.swift.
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
    /// container store is shared across installed builds (`ContainerEngine.defaultStorageRoot`), so
    /// the launch-time disk GC uses this to reap only its own channel's clones and never another
    /// build's. A non-release build owns names ending in its `channelSuffix`; the stable release owns
    /// names carrying none of the non-release tags.
    public nonisolated static func ownsContainer(named name: String) -> Bool {
        channelSuffix.isEmpty
            ? !nonReleaseSuffixes.contains(where: name.hasSuffix)
            : name.hasSuffix(channelSuffix)
    }

    /// Stable container name for a session. Lowercased because `UUID().uuidString` (hence
    /// `SessionID.short`) is uppercase, while container names are conventionally lowercase
    /// and our reconcile parser matches lowercase hex. Carries the per-channel `channelSuffix`.
    public nonisolated static func containerName(for session: SessionID) -> String {
        "nucleic-\(session.short.lowercased())\(channelSuffix)"
    }

    /// The logical-name prefix every throwaway box a session creates with `linux_container` carries
    /// (`ClaudeCodeBackend.agentContainerName`). Session-scoped by construction, so a name test is
    /// enough to tell which chat owns a scratch box — used by the Systems inventory's attribution and
    /// by ``holdForBackgroundWait(_:)``, which has to cover a chat's scratch boxes as well as its own
    /// sandbox. The per-channel suffix rides on the *end* of the composed name, so it isn't here.
    public nonisolated static func agentContainerPrefix(for session: SessionID) -> String {
        "\(agentContainerNamePrefix)\(session.short.lowercased())-"
    }

    /// The session-agnostic head of that name — "is this logical name a scratch box at all?", for
    /// the sweeps that reason about every chat's boxes at once.
    public nonisolated static let agentContainerNamePrefix = "nucleic-scr-"

    /// The single **primary** container shared by all Nucleic Control projects that haven't
    /// opted into per-session containers. Deliberately not of the `nucleic-<8 hex>` shape, so
    /// the reconcile/list parser never mistakes it for a per-session container (and so a
    /// per-session `teardown` — which computes a `nucleic-<short>` name — never removes it).
    /// Its busy/idle lifecycle is ref-counted by name across every control session that uses it.
    /// Used by every backend when backend-splitting is off; with splitting on, each agent family
    /// gets its own suffixed sibling (`-claude`/`-codex`/`-xai`) instead. Carries the per-channel
    /// `channelSuffix`.
    public static let sharedControlContainerName = "nucleic-control" + channelSuffix

    /// The per-family shared control containers, used only when
    /// `ContainerServiceSettings.splitControlContainersByBackend` is on — one sandbox per agent
    /// family so competitive Claude / GPT / xAI agents can't kill each other's processes
    /// ("agenticide") in a shared box. Same non-`nucleic-<8 hex>` shape as the primary, so they're
    /// likewise invisible to the per-session list parser. Each carries the `channelSuffix` at the
    /// very end (e.g. `nucleic-control-codex-beta`).
    public static let claudeControlContainerName = "nucleic-control-claude" + channelSuffix
    public static let codexControlContainerName = "nucleic-control-codex" + channelSuffix
    public static let xaiControlContainerName = "nucleic-control-xai" + channelSuffix
    public static let opencodeControlContainerName = "nucleic-control-opencode" + channelSuffix
    public static let openclawControlContainerName = "nucleic-control-openclaw" + channelSuffix
    public static let hermesControlContainerName = "nucleic-control-hermes" + channelSuffix
    public static let cursorControlContainerName = "nucleic-control-cursor" + channelSuffix

    /// Every shared control container name that can exist. Lifecycle sweeps (reconcile, teardown,
    /// status, recreate) iterate this so they stay correct no matter how the split setting is
    /// currently configured — e.g. turning splitting back off still reaps the per-family containers.
    public static let allSharedControlContainerNames =
        [sharedControlContainerName, claudeControlContainerName,
         codexControlContainerName, xaiControlContainerName,
         opencodeControlContainerName, openclawControlContainerName,
         hermesControlContainerName, cursorControlContainerName]

    /// The shared control container a session should use, given its backend and whether
    /// backend-splitting is on. With splitting off, every backend shares `nucleic-control`; with it
    /// on, each agent family gets its own sandbox: Claude → `nucleic-control-claude`, GPT/Codex →
    /// `nucleic-control-codex`, xAI/Grok → `nucleic-control-xai`.
    public nonisolated static func sharedContainerName(
        for backend: BackendID, split: Bool
    ) -> String {
        guard split else { return sharedControlContainerName }
        switch backend {
        case .claudeCode: return claudeControlContainerName
        case .codex, .codexExec: return codexControlContainerName
        case .grok: return xaiControlContainerName
        case .opencode: return opencodeControlContainerName
        case .openclaw: return openclawControlContainerName
        case .hermes: return hermesControlContainerName
        case .cursorAgent: return cursorControlContainerName
        case .acp: return sharedControlContainerName
        }
    }

    // MARK: - Randomized physical names

    /// The logical control-container names that run under a **randomized** physical name: the
    /// per-agent-family containers. The primary `sharedControlContainerName` is excluded — when
    /// splitting is off it's the lone control sandbox, so there's no sibling for an agent to target.
    public nonisolated static let randomizedControlNames: Set<String> =
        [claudeControlContainerName, codexControlContainerName, xaiControlContainerName,
         opencodeControlContainerName, openclawControlContainerName,
         hermesControlContainerName, cursorControlContainerName]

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

    /// Compose the physical name for a randomized control container from a fun `word`:
    /// `nucleic-control-<word><channelSuffix>`. Crucially the agent *family is not encoded* — all
    /// split families share the `nucleic-control-…` shape — so an agent that glimpses a sibling's
    /// name can't tell which family (Claude / Codex / xAI) it serves, only the trusted host UI maps
    /// name → type. The channel tag stays last so the disk-GC's `ownsContainer` scoping still works.
    /// Pure, for testability.
    public nonisolated static func physicalControlName(word: String) -> String {
        "nucleic-control-\(word)\(channelSuffix)"
    }

    /// The physical name a logical name currently maps to (identity until materialized).
    private func physical(_ logical: String) -> String { physicalNames[logical] ?? logical }

    /// Resolve (allocating on first use) the physical name for `logical`. Randomized control names
    /// get a fresh fun-word physical name — distinct from every other live sandbox's, so the three
    /// split families never collide on a word; everything else maps to itself.
    private func materializePhysical(_ logical: String) -> String {
        if let existing = physicalNames[logical] { return existing }
        guard Self.randomizedControlNames.contains(logical) else {
            physicalNames[logical] = logical
            return logical
        }
        let used = Set(physicalNames.values)
        var phys = Self.physicalControlName(word: Self.randomFunWord())
        var tries = 0
        while used.contains(phys) && tries < 50 {
            phys = Self.physicalControlName(word: Self.randomFunWord())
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
            let (_, gateway) = try await engine.ensureRunning(spec.renamed(phys))
            await attachKernelGate(spec, physical: phys)
            if spec.installCloudflared { await ensureCloudflared(logical: spec.name, physical: phys) }
            if spec.name.hasPrefix(Self.agentContainerNamePrefix) {
                agentContainerSpecs[spec.name] = spec
            }
            return (spec.name, gateway)
        } catch {
            // Roll back the activity bump so a failed start doesn't pin the container busy.
            finishBookkeeping(spec.name)
            throw error
        }
    }

    /// Hand the container's current VM generation to the kernel gate (docs/HYDRANGEAOS_KERNEL_GATE.md
    /// G3), which pushes its lock-projected policy and subscribes to its events. Idempotent per
    /// generation, so the every-turn call costs one actor hop; a replaced VM (restart, emergency
    /// replacement) is a new generation and re-attaches. Darwin engine only — the wslc engine has no
    /// guest gate.
    private func attachKernelGate(_ spec: ContainerSpec, physical phys: String) async {
        #if canImport(Containerization)
        guard let engine = engine as? ContainerEngine,
            let transport = engine.gateTransport(name: phys)
        else { return }
        await HydrangeaGateCoordinator.shared.containerRunning(
            HydrangeaGateContainerDescriptor(
                containerID: phys, logicalName: spec.name, kind: .session,
                writableMounts: spec.mounts.filter { !$0.readOnly }.map(\.container)),
            transport: transport)
        #endif
    }

    /// The container's kernel-gate diagnostic (`gate: observe (2 subjects)`, `gate: unavailable
    /// (…)`), keyed by logical name; nil when the gate never attached (not running, non-Darwin).
    public func kernelGateStatus(name: String) async -> HydrangeaGateStatus? {
        await HydrangeaGateCoordinator.shared.status(container: physical(name))
    }

    /// Put `cloudflared` in the container for a project with "SSH over cloudflared" on, before the
    /// turn's first command runs — the ssh configs written into the session's home name it by
    /// absolute path, so it has to exist by the time git or the agent opens a connection.
    ///
    /// Runs here, on the start path, rather than in the image or the fresh-clone seed: the shared
    /// control container is long-lived and its rootfs was cloned long before anyone ticked the
    /// checkbox, so a seed-time install would never reach it. The script is idempotent (it exits
    /// early when the binary is already there) and memoized per container, so the steady-state cost
    /// is nothing. Best-effort: a failed download is logged and the turn proceeds — ssh then fails
    /// with cloudflared's own "no such file" against the ProxyCommand, which is a far more legible
    /// failure than refusing to start the container.
    private func ensureCloudflared(logical: String, physical phys: String) async {
        guard !cloudflaredInstalled.contains(logical) else { return }
        let result = await engine.runCapturing(
            name: phys,
            argv: ["sh", "-c", CloudflaredSSH.installScript()],
            env: [
                "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "HOME": "/root",
            ],
            uid: 0, gid: 0)
        guard let result, result.exitCode == 0 else {
            containerHealthLog.error(
                "cloudflared install failed in \(phys, privacy: .public): \(result?.output ?? "container not running", privacy: .public)"
            )
            return
        }
        cloudflaredInstalled.insert(logical)
    }

    /// Run `argv` inside the named container, returning a process handle (forwards to the engine;
    /// no lifecycle effect). The handle streams the guest process's stdio over vsock and satisfies
    /// the same `ProcessHandle` contract a host spawn does.
    public func exec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int? = nil, gid: Int? = nil
    ) async throws -> any ProcessHandle {
        // A turn which passed `ensureRunning` just before quorum must still join the replacement
        // barrier rather than enter the confirmed-dead generation.
        if admissionFrozen[name] != nil, let pending = pendingLifecycle[name] {
            await pending.value
        }
        // Hard per-session memory ceiling, opt-in and ONLY for the shared control container (per-session
        // sandbox containers already run one session each, so a cap there would just throttle that one
        // session). When set, each control-session exec gets its own cgroup `memory.max` so one session
        // can't consume the whole shared box before its own OOM. 0 = off (see `controlPerSessionMemoryGiB`).
        var memoryLimitBytes: UInt64? = nil
        if Self.allSharedControlContainerNames.contains(name) {
            let gib = ContainerServiceSettings.controlPerSessionMemoryGiB
            if gib > 0 { memoryLimitBytes = UInt64(gib) * 1024 * 1024 * 1024 }
        }
        return try await engine.exec(
            name: physical(name), workdir: workdir, env: env, argv: argv, uid: uid, gid: gid,
            memoryLimitBytes: memoryLimitBytes)
    }

    /// Mark a turn finished. When the last in-flight turn ends, arm the idle timer.
    public func finished(name: String) {
        finishBookkeeping(name)
    }

    /// Register one live run against the currently retained VM generation. The callback is the
    /// provider-owned outcome path; it must be idempotent because a run watchdog may settle first.
    func registerContainerAttachedRun(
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
    func unregisterContainerAttachedRun(_ registration: ContainerAttachedRunRegistration) {
        let key = GenerationKey(
            containerName: registration.containerName, generation: registration.generation)
        attachedRuns[key]?[registration.id] = nil
        leaseExhaustions[key]?[registration.id] = nil
        silenceOutcomeDeliveredRuns[key]?.remove(registration.id)
        if attachedRuns[key]?.isEmpty == true {
            attachedRuns[key] = nil
            leaseExhaustions[key] = nil
            silenceSuspectGenerations.remove(key)
            silenceIncidentWindows[key] = nil
            silenceOutcomeDeliveredRuns[key] = nil
        }
    }

    /// One attached turn exhausted its 90-second expected-activity lease. Correlation is entirely
    /// generation-scoped: a stale registration, fewer than K attached sessions, or onsets spread
    /// beyond the ten-second window can never create a container-wide signal.
    func expectedActivityLeaseExhausted(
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
        containerHealthLog.error(
            "activity_lease exhausted container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) session=\(run.sessionID.rawValue, privacy: .public) run=\(run.id.uuidString, privacy: .public) silence_onset_nanos=\(activity.silenceOnsetNanos, privacy: .public) last_event=\(activity.lastEvent.rawValue, privacy: .public) expected=\(activity.expectedActivity.rawValue, privacy: .public) attached_sessions=\(attachedCount, privacy: .public)")

        // Runs whose leases expire just after the Kth reporter are part of the already-filed
        // incident when their onset still fits its ten-second span. The first K may tear down
        // quickly, so this check intentionally precedes the current attached-count guard.
        if let incident = silenceIncidentWindows[key] {
            let lower = min(incident.lowerBound, activity.silenceOnsetNanos)
            let upper = max(incident.upperBound, activity.silenceOnsetNanos)
            if upper - lower <= Self.crossSessionSilenceWindowNanos {
                var delivered = silenceOutcomeDeliveredRuns[key] ?? []
                if delivered.insert(run.id).inserted {
                    silenceOutcomeDeliveredRuns[key] = delivered
                    silenceIncidentWindows[key] = lower...upper
                    containerHealthLog.error(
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
            containerHealthLog.info(
                "activity_correlation decision=insufficient_attached_sessions container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attached_sessions=\(attachedCount, privacy: .public) required=\(Self.crossSessionSilenceQuorum, privacy: .public)")
            return
        }

        leaseExhaustions[key] = leaseExhaustions[key]?.filter { _, item in
            item.isCurrentEpoch()
                && attachedRuns[key]?[item.run.id] != nil
        }
        let sorted = (leaseExhaustions[key] ?? [:]).values.sorted {
            $0.activity.silenceOnsetNanos < $1.activity.silenceOnsetNanos
        }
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
            containerHealthLog.info(
                "activity_correlation decision=onsets_outside_window container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) exhausted_sessions=\(sorted.count, privacy: .public) window_seconds=\(Self.crossSessionSilenceWindowNanos / 1_000_000_000, privacy: .public)")
            return
        }
        let correlated = sorted.filter { correlatedIDs.contains($0.run.id) }

        let firstHealthEvent = silenceSuspectGenerations.insert(key).inserted
        if firstHealthEvent,
           let first = correlated.first?.activity.silenceOnsetNanos,
           let last = correlated.last?.activity.silenceOnsetNanos {
            silenceIncidentWindows[key] = first...last
        }
        var delivered = silenceOutcomeDeliveredRuns[key] ?? []
        let affected = correlated.filter {
            $0.isCurrentEpoch() && attachedRuns[key]?[$0.run.id] != nil
                && delivered.insert($0.run.id).inserted
        }
        silenceOutcomeDeliveredRuns[key] = delivered
        guard !affected.isEmpty else { return }

        let diagnostics = correlated.map {
            "\($0.run.sessionID.rawValue):last=\($0.activity.lastEvent.rawValue),expected=\($0.activity.expectedActivity.rawValue)"
        }.joined(separator: ";")
        if firstHealthEvent {
            containerHealthLog.fault(
                "generation_health event=cross_session_silence container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) affected_sessions=\(correlated.count, privacy: .public) activity=\(diagnostics, privacy: .public) action=surface_errors_and_probe_no_restart")
        } else {
            containerHealthLog.error(
                "activity_correlation decision=additional_affected_runs container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) affected_sessions=\(affected.count, privacy: .public) activity=\(diagnostics, privacy: .public)")
        }

        await deliverSharedContainerStallOutcome(for: key, affected: Array(affected))

        // D2 is evidence only in Phase 1. This existing D4 entry point starts independent probes;
        // it deliberately records neither ping nor spawn evidence and cannot authorize replacement.
        if firstHealthEvent {
            await generationEvidence(.crossSessionSilence(
                containerName: key.containerName, generation: key.generation.generation))
        }
    }

    private func deliverSharedContainerStallOutcome(
        for key: GenerationKey, affected: [LeaseExhaustion]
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
                    message: "Several sessions in this shared container stopped receiving expected activity. "
                        + "This turn was stopped with a recoverable container-stall error and is safe to retry. "
                        + "The container was not automatically restarted.")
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
    func expectedActivityLeaseResumed(
        _ registration: ContainerAttachedRunRegistration, activityEpoch: UInt64
    ) {
        let key = GenerationKey(
            containerName: registration.containerName, generation: registration.generation)
        guard let exhausted = leaseExhaustions[key]?[registration.id],
              activityEpoch > exhausted.activity.activityEpoch
        else { return }
        leaseExhaustions[key]?.removeValue(forKey: registration.id)
        silenceOutcomeDeliveredRuns[key]?.remove(registration.id)
        containerHealthLog.notice(
            "activity_lease resumed container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) run=\(registration.id.uuidString, privacy: .public)")
    }

    /// Keep the session's containers alive across a **background wait** — it armed a `nucleic_monitor`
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
        let prefix = Self.agentContainerPrefix(for: session)
        return [Self.containerName(for: session)]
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
    public func sampleResourceUsage(name: String) async -> ContainerResourceSample? {
        await engine.sampleResourceUsage(name: physical(name))
    }

    /// Specs for scratch boxes owned by `session`, including idle-stopped clones. The session prefix
    /// is the ownership boundary: callers cannot recover or address another chat's container even if
    /// they know its logical name.
    public func agentContainerSpecs(for session: SessionID) -> [ContainerSpec] {
        let prefix = Self.agentContainerPrefix(for: session)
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
        let removed = await engine.remove(name: physical(name))
        physicalNames[name] = nil
        agentContainerSpecs[name] = nil
        cloudflaredInstalled.remove(name)
        return removed
    }

    private func finishBookkeeping(_ name: String) {
        let remaining = max(0, (active[name] ?? 0) - 1)
        active[name] = remaining
        lastActivity[name] = Date()
        if remaining == 0 { armIdleTimer(name) }
    }

    /// Stop and remove the session's container **and every throwaway box it created**. When
    /// `waitForActive` is true, first wait for any in-flight turn in that container to finish
    /// (graceful — used when sandboxing is turned off for a project); otherwise remove immediately
    /// (archive/delete). Returns the container name if it could NOT be removed, so the caller can
    /// warn the user; `nil` on success (including when no such container existed).
    ///
    /// The scratch boxes matter as much as the sandbox: agents are told to run builds and test
    /// suites in `linux_container` boxes, so a busy chat accumulates several multi-gigabyte rootfs
    /// clones under names this per-session `nucleic-<short>` computation can't reach. They used to
    /// outlive every archive and delete, which is most of the disk a "cleaned up" chat left behind.
    @discardableResult
    public func teardown(_ session: SessionID, waitForActive: Bool = false) async -> String? {
        let name = Self.containerName(for: session)
        if waitForActive { await waitUntilIdle(name) }
        cancelIdleTimer(name)
        pinned.remove(name)
        active[name] = nil
        idleTimeouts[name] = nil
        lastActivity[name] = nil
        let removed = await engine.remove(name: physical(name))
        physicalNames[name] = nil
        cloudflaredInstalled.remove(name)
        // Snapshot before removing: `removeAgentContainer` mutates `physicalNames`.
        let prefix = Self.agentContainerPrefix(for: session)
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
    /// reach these (it derives a `nucleic-<short>` name), so AppStore calls this once the last
    /// control session is gone.
    public func teardownShared() async {
        for name in Self.allSharedControlContainerNames {
            guard (active[name] ?? 0) == 0 else { continue }
            cancelIdleTimer(name)
            active[name] = nil
            idleTimeouts[name] = nil
            await engine.remove(name: physical(name))
            physicalNames[name] = nil  // next creation re-randomizes
            cloudflaredInstalled.remove(name)
            await onSharedContainerRemoved?(name)  // release the container-scoped approval server + socket
        }
    }

    /// Health of the shared Nucleic Control container(s), for the Control panel. Reports running /
    /// exists if *any* shared control container (Claude or the split-out Codex one) is up. Best-
    /// effort: a running probe (`exec true`) first — the common case — falling back to an existence
    /// check only when none is running.
    public func controlContainerStatus() async -> (exists: Bool, running: Bool) {
        var exists = false
        for name in Self.allSharedControlContainerNames {
            let phys = physical(name)
            if await engine.isRunning(phys) { return (true, true) }
            if await engine.containerExists(phys) { exists = true }
        }
        return (exists, false)
    }

    /// The shared control containers that currently exist this run, each with its friendly type
    /// label and its **actual (randomized) name**, for the Control panel — which shows the type as
    /// the heading and the opaque name as subtext. Only materialized containers appear.
    public func controlContainers() async -> [ControlContainerEntry] {
        var out: [ControlContainerEntry] = []
        for logical in Self.allSharedControlContainerNames {
            let phys = physical(logical)
            let running = await engine.isRunning(phys)
            var exists = running
            if !exists { exists = await engine.containerExists(phys) }
            guard exists else { continue }
            out.append(ControlContainerEntry(
                typeLabel: Self.controlTypeLabel(forLogical: logical), name: phys,
                logicalName: logical, running: running))
        }
        return out
    }

    /// Every container materialized during this app run, including stopped clones retained for a
    /// later turn. This is the superset needed by Systems: shared boxes, per-session sandboxes, and
    /// session-owned `linux_container` scratch boxes all pass through `ensureRunning` and therefore
    /// have an entry here. Runtime checks fan out because one unresponsive guest must not serialize
    /// the whole sidebar.
    func materializedContainers() async -> [MaterializedContainerEntry] {
        let candidates = physicalNames.map {
            (logicalName: $0.key, physicalName: $0.value)
        }
        let engine = self.engine
        return await withTaskGroup(of: MaterializedContainerEntry?.self) { group in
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
                    return MaterializedContainerEntry(
                        logicalName: candidate.logicalName,
                        physicalName: candidate.physicalName,
                        running: running)
                }
            }

            var entries: [MaterializedContainerEntry] = []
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
    ) async -> [String: ContainerResourceSample] {
        let engine = self.engine
        let names = logicalNames.map { Array($0).sorted() } ?? Self.allSharedControlContainerNames
        let targets = names.map { ($0, physical($0)) }
        return await withTaskGroup(of: (String, ContainerResourceSample?).self) { group in
            for (logicalName, physicalName) in targets {
                group.addTask {
                    let sample = await withCancellingTimeout(Self.controlUsagePerContainerDeadlineSeconds) {
                        await engine.sampleResourceUsage(name: physicalName)
                    }
                    return (logicalName, sample)
                }
            }

            var out: [String: ContainerResourceSample] = [:]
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
    public func controlDownloadProgress() async -> ContainerDownloadProgress? {
        await engine.currentDownloadProgress()
    }

    /// Post-mortem for an agent that exited 137/SIGKILL in container `name`: was the container
    /// itself taken down, did the kernel OOM-kill, or was it killed while healthy? Forwards to the
    /// runtime; pure lookup, no lifecycle effect. Best-effort.
    public func diagnoseContainerKill(name: String) async -> ContainerKillDiagnosis {
        await engine.diagnoseKill(name: physical(name))
    }

    /// End-to-end probe of the container's control plane (loopback bridge → relayed socket → host
    /// approval server), run from inside the guest. Pure lookup, no lifecycle effect. Used by the
    /// spawn-stall watchdog to identify which hop is dead instead of guessing.
    public func probeControlPlane(name: String) async -> ContainerEngine.ControlPlaneProbe {
        await engine.probeControlPlane(name: physical(name))
    }

    // MARK: - Phase-1 emergency replacement quorum

    /// Cross-session detectors call this to start independent probes. This API deliberately does
    /// not record ping or spawn evidence itself, so correlation cannot satisfy either quorum half.
    func generationEvidence(_ evidence: ContainerGenerationEvidence) async {
        await startSpawnTimeoutObservationIfNeeded()
        switch evidence {
        case .crossSessionSilence(let containerName, let reportedGeneration):
            guard let generation = await emergencyGeneration(for: containerName),
                  reportedGeneration == nil || reportedGeneration == generation.generation
            else { return }
            let key = GenerationKey(containerName: containerName, generation: generation)
            containerHealthLog.notice(
                "quorum probe_trigger source=cross_session_silence container=\(containerName, privacy: .public) generation=\(generation.generation, privacy: .public)")
            startFreshChannelProbe(for: key)
        }
    }

    private func startSpawnTimeoutObservationIfNeeded() async {
        guard !observingSpawnTimeouts else { return }
        observingSpawnTimeouts = true
        let stream = await SpawnAttemptPhaseTimeoutEvents.shared.stream()
        Task { [weak self] in
            for await event in stream {
                await self?.recordSpawnTimeout(event)
            }
        }
    }

    private func emergencyGeneration(for logicalName: String) async -> ContainerEmergencyGeneration? {
        #if canImport(Containerization)
        guard let engine = engine as? ContainerEngine else { return nil }
        return engine.emergencyGeneration(name: physical(logicalName))
        #else
        return nil
        #endif
    }

    private func recordSpawnTimeout(_ event: SpawnAttemptPhaseTimeoutEvent) async {
        guard let reportedGeneration = event.generation,
              let generation = await emergencyGeneration(for: event.containerName),
              generation.generation == reportedGeneration
        else {
            containerHealthLog.info(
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
        containerHealthLog.error(
            "quorum spawn_timeout container=\(event.containerName, privacy: .public) generation=\(reportedGeneration, privacy: .public) attempt=\(event.attemptID.uuidString, privacy: .public) phase=\(event.phase.rawValue, privacy: .public) distinct_attempts=\(state.spawnTimeouts.count, privacy: .public)")
        await evaluateInterimQuorum(for: key, quorumObservedAt: event.occurredAt)
        startFreshChannelProbe(for: key)
    }

    private func startFreshChannelProbe(for key: GenerationKey) {
        guard !retiringGenerations.contains(key), freshProbeInFlight.insert(key).inserted else {
            return
        }
        #if canImport(Containerization)
        guard let engine = engine as? ContainerEngine else {
            freshProbeInFlight.remove(key)
            return
        }
        let physicalName = physical(key.containerName)
        Task { [weak self] in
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
                    return
                case .staleGeneration:
                    await self?.finishFreshChannelProbe(for: key)
                    return
                case .failed(let detail):
                    await self?.recordFreshChannelPingFailure(
                        for: key, attempt: attempt, detail: detail)
                }
                if attempt < Self.emergencyFreshPingFailureQuorum {
                    try? await Task.sleep(nanoseconds: Self.emergencyFreshPingSpacingNanos)
                }
            }
            await self?.finishFreshChannelProbe(for: key)
        }
        #else
        freshProbeInFlight.remove(key)
        #endif
    }

    private func recordFreshChannelPingSuccess(for key: GenerationKey, attempt: Int) {
        guard !retiringGenerations.contains(key) else { return }
        var state = interimQuorum[key] ?? InterimQuorumState()
        state.consecutivePingFailures = 0
        interimQuorum[key] = state
        containerHealthLog.info(
            "quorum fresh_ping responsive container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attempt=\(attempt, privacy: .public)")
    }

    private func recordFreshChannelPingFailure(
        for key: GenerationKey, attempt: Int, detail: String
    ) async {
        guard !retiringGenerations.contains(key) else { return }
        var state = interimQuorum[key] ?? InterimQuorumState()
        state.consecutivePingFailures += 1
        interimQuorum[key] = state
        containerHealthLog.error(
            "quorum fresh_ping failed container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attempt=\(attempt, privacy: .public) consecutive=\(state.consecutivePingFailures, privacy: .public) detail=\(detail, privacy: .public)")
        await evaluateInterimQuorum(for: key, quorumObservedAt: Date())
    }

    private func finishFreshChannelProbe(for key: GenerationKey) {
        freshProbeInFlight.remove(key)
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
            containerHealthLog.error(
                "quorum replacement rate_limited container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) recent=\(history.count, privacy: .public)")
            return
        }
        history.append(now)
        automaticReplacementHistory[key.containerName] = history

        replacementInFlight.insert(key)
        retiringGenerations.insert(key)
        admissionFrozen[key.containerName] = key.generation
        let runs = attachedRuns.removeValue(forKey: key).map { Array($0.values) } ?? []
        containerHealthLog.fault(
            "quorum replacement decided container=\(key.containerName, privacy: .public) generation=\(key.generation.generation, privacy: .public) attached_sessions=\(runs.count, privacy: .public) ping_failures=\(refreshed.consecutivePingFailures, privacy: .public) spawn_timeouts=\(refreshed.spawnTimeouts.count, privacy: .public)")

        let physicalName = physical(key.containerName)
        #if canImport(Containerization)
        guard let containerEngine = engine as? ContainerEngine else {
            replacementInFlight.remove(key)
            admissionFrozen[key.containerName] = nil
            return
        }
        let stopRequestDeadline = ContinuousClock.now.advanced(
            by: Self.emergencyStopRequestDeadline)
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
                containerHealthLog.fault(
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
                containerHealthLog.fault(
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
        #else
        replacementInFlight.remove(key)
        admissionFrozen[key.containerName] = nil
        #endif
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
        containerHealthLog.notice(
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
    /// and `ContainerEngine.restart` intentionally reuses that network object.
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
        let keep = Set(activeSessions.map { Self.containerName(for: $0) })
        // No `keepPrefixes` here on purpose: a fresh process has no live guests, so the scratch
        // boxes are pure disk and their owners can recreate them on demand. Launch is the one moment
        // we can reclaim them without risking a box a running agent still expects.
        await engine.reconcileDisk(keepNames: keep, keepPrefixes: [])
        agentContainerSpecs.removeAll()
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
    /// engine independently refuses to delete anything live (``SandboxEngine/reconcileDisk``), so a
    /// wrong keep-list here can waste a rebuild but can never corrupt a running guest.
    public func reclaimIdleClones(
        keepSessions: [SessionID], scratchIdleRetention: TimeInterval?
    ) async {
        let keepPrefixes = Set(keepSessions.map { Self.agentContainerPrefix(for: $0) })
        let cutoff = scratchIdleRetention.map { Date().addingTimeInterval(-$0) }
        let scratch = physicalNames.keys
            .filter { $0.hasPrefix(Self.agentContainerNamePrefix) }.sorted()
        for name in scratch {
            guard (active[name] ?? 0) == 0, !pinned.contains(name) else { continue }
            let ownerKept = keepPrefixes.contains(where: name.hasPrefix)
            let quiet = cutoff.map { (lastActivity[name] ?? .distantPast) < $0 } ?? false
            guard !ownerKept || quiet else { continue }
            await removeAgentContainer(name: name)
        }

        var keepNames = Set(keepSessions.map { physical(Self.containerName(for: $0)) })
        // The shared control boxes are ref-counted across every control chat and rebuilt only on an
        // explicit "recreate" — unlike at launch, dropping one here would yank it out from under
        // whatever chats are using it.
        keepNames.formUnion(Self.allSharedControlContainerNames.map { physical($0) })
        keepNames.formUnion(active.filter { $0.value > 0 }.keys.map { physical($0) })
        keepNames.formUnion(pinned.map { physical($0) })
        await engine.reconcileDisk(
            keepNames: keepNames,
            // Scratch clones a *kept* chat owns but this process has no record of — created before
            // the last restart. They're not in `physicalNames`, so nothing above can name them.
            keepPrefixes: keepPrefixes)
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
            await engine.remove(name: physical(name))
            physicalNames[name] = nil  // force a fresh random name on the next creation
            cloudflaredInstalled.remove(name)
            await onSharedContainerRemoved?(name)  // release the container-scoped approval server + socket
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
        for name in Self.allSharedControlContainerNames {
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

    /// Refresh the npm-based agent CLIs (Codex + Claude Code) **in place** inside every running
    /// shared control container — the "Check for updates" action. Runs `npm install -g …@latest`
    /// as root so a new Codex/Claude Code release (and the models it unlocks) is available
    /// immediately, without a full image re-pull or an app update. Only touches containers that are
    /// currently live — an in-place upgrade only makes sense against a running guest; a stopped one
    /// gets the fresh CLI the next time its rootfs is (re-)created from a rebuilt image. Grok is
    /// installed via its own curl installer into a root-only tree and isn't refreshed here; it rides
    /// image re-creation. Best-effort per container; returns a per-container summary. The busy
    /// ref-count is bumped for the duration so the idle timer can't stop a container mid-update.
    public func updateAgentCLIs() async -> [AgentCLIUpdateResult] {
        // Root env with a full PATH (npm lives at /usr/local/bin) and the update-notifier silenced.
        let env = [
            "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME": "/root",
            "NO_UPDATE_NOTIFIER": "1",
        ]
        var results: [AgentCLIUpdateResult] = []
        for name in Self.allSharedControlContainerNames {
            let phys = physical(name)
            guard await engine.isRunning(phys) else { continue }
            let label = Self.controlTypeLabel(forLogical: name)

            cancelIdleTimer(name)
            active[name, default: 0] += 1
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
            finishBookkeeping(name)
        }
        return results
    }

    /// Whether the registry serves a newer sandbox base image than the one currently unpacked (the
    /// asset auto-update check), compared cheaply by manifest digest. Forwards to the engine; no
    /// lifecycle effect and never re-pulls — the caller applies an available update via
    /// ``recreateShared``.
    public func checkImageUpdate() async -> ImageUpdateStatus {
        await engine.checkDefaultImageUpdate()
    }

    /// Download the sandbox base image now if it isn't cached yet — the app's on-launch
    /// first-install fetch, so a new install is ready to run Nucleic Control sessions instead of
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

import Foundation
import HydrangeaProtocol
import HydrangeaTransfer
import HydrangeaMirror
import HydrangeaCore

private struct HydrangeaNodeTransferClaimProjection: HydrangeaTransferClaimProjection {
    let downstream: any HydrangeaTransferClaimProjection
    let events: AsyncStream<HydrangeaNode.Event>.Continuation

    func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async {
        await downstream.publishTransferClaims(snapshot)
        events.yield(.transferClaimsChanged(snapshot))
    }
}

/// The node facade. One actor owns each server/client generation, pairing lifetime, correlation
/// state, and the replacement snapshots emitted to observers.
public actor HydrangeaNode {
    public enum ConfigurationError: Error, Sendable, Equatable {
        case dispatchDelegateRequired(profile: Profile)
    }

    public enum Event: Codable, Sendable, Equatable {
        case serverDiagnosticsChanged(HydrangeaServerDiagnostics)
        case pairingWindowChanged(HydrangeaPairingWindow?)
        case inboundPairingRequested(HydrangeaInboundPairingRequest)
        case inboundPairingClosed(
            requestID: UUID,
            reason: HydrangeaInboundPairingCloseReason
        )
        case pairedDevicesChanged([HydrangeaPairedDevice])
        case clientDiagnosticsChanged(HydrangeaClientDiagnostics)
        case peersChanged(HydrangeaPeerSnapshot)
        case appEvent(peerDeviceID: String, message: HydrangeaAppMessage)
        case runnerPresenceChanged(hostID: String, presence: RunnerPresence)
        case runnerPresenceRemoved(hostID: String)
        case dispatchOutcome(HydrangeaDispatchOutcome)
        case durabilityDiagnosticsChanged(HydrangeaDurabilityDiagnostics)
        case headAdvanced(HydrangeaHead)
        case lockLedgerAdvanced(HydrangeaHead)
        case transferClaimsChanged(HydrangeaTransferClaimSnapshot)
        case settingsChanged(HydrangeaSettingsSnapshot)
        /// The host's condition changed in a way presence or the app cares about: the battery
        /// bucket, a strain, the power source, the lid or a pending transition (AGENT_EVACUATION
        /// R2). Emitted once for the first reading, never for a re-read of an unchanged one.
        case hostConditionChanged(HydrangeaHostCondition)
        /// The node loaded this device's identity and installed it as the owner-device id — ahead
        /// of durability start-up, before any lease commits. The app memoises the host id from
        /// here instead of re-reading the keychain on every projection access.
        case identityResolved(hostID: String)
        /// An explicit evacuation's progress (AGENT_EVACUATION R5, R11): the same values
        /// `evacuationEvents` yields, for a consumer that already reads this stream.
        case evacuation(HydrangeaEvacuationEvent)
    }

    public nonisolated let diagnostics: HydrangeaDiagnostics
    public nonisolated let events: AsyncStream<Event>
    public nonisolated let durabilityPort: HydrangeaNodeDurabilityPort

    public internal(set) var configuration: Configuration
    let delegates: Delegates
    public nonisolated let serverDependencies: HydrangeaNodeServerDependencies
    public nonisolated let persistenceCoordinator: HydrangeaPersistenceCoordinator
    let eventsContinuation: HydrangeaNodeEventContinuation
    let diagnosticsLog: HydrangeaNodeDiagnosticsLog
    public nonisolated let durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox
    let durabilityAnnouncementIngress: HydrangeaDurabilityAnnouncementIngress
    public nonisolated let transferClaimAuthority: HydrangeaTransferClaimAuthority
    /// The node's one project fence — the outer lock of the global project-then-session order.
    /// Periodic capture, the dispatch barrier, integration, session transfer and materialization
    /// all arbitrate through this instance; a second one would arbitrate nothing.
    public nonisolated let projectMutationFence: HydrangeaProjectMutationFence
    let transferEngine: HydrangeaTransferEngine
    /// The drill seam (docs/AGENT_EVACUATION.md R19), built from `configuration.drills` and nil
    /// unless the host opted in (I6). A fault point reads it as `drills?.faultPoint(...)`, which
    /// with drills off is a nil check. It is built on the node's injected clock, so a drill's
    /// expiry and a blackout's end read the same time as every other node timer.
    public nonisolated let drills: HydrangeaDrillController?
    /// The trace (C3, hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7): the ingest queue, the
    /// correlator and the producer for the sessions this host owns, plus the legacy import. Its
    /// `ingest` is a no-op unless `configuration.traceEnabled`.
    public nonisolated let trace: HydrangeaNodeTrace
    /// Replication of the `hydrangea-trace/` root's chains (§3.2–3.3), routed by every replication
    /// seam through the durability box, whatever `traceEnabled` says.
    public nonisolated let traceReplication: HydrangeaNodeTraceReplication
    let traceAnnouncer: HydrangeaNodeTraceAnnouncer
    let traceTransferBridge: HydrangeaNodeTraceTransferBridge

    /// Installed when the host has its identity and persistence ports. The monitor exposes its
    /// own typed event stream for app consumers, without changing the facade event enum.
    public private(set) var resuscitationMonitor: HydrangeaResuscitationMonitor?
    /// Live project convergence (B5), built on first start when `Delegates.convergence` is set.
    var convergenceService: HydrangeaNodeConvergence?
    /// Live lanes (B5 wave 2): the lane server and the standby's follower, built with it.
    var laneService: HydrangeaNodeLanes?
    /// The live transcript tap (B5 wave 4): the server bridge notes every `HostMsg.events`
    /// fan-out here without awaiting, and the lane service pumps the streamed ones every 50 ms.
    nonisolated let laneTranscriptTap = HydrangeaLaneTranscriptTap()
    /// The owner's elected standbys (B6), read synchronously by the host when it stamps a summary.
    nonisolated let standbyAssignments = HydrangeaStandbyAssignments()
    /// Cross-host workspace leases (C5): the grantor service behind `Delegates.workspaceLeases`,
    /// the borrower client, and the borrowed sessions' grantors the host stamps on summaries.
    var leaseGrantor: HydrangeaLeaseGrantor?
    var leaseBorrower: HydrangeaLeaseBorrower?
    nonisolated let leaseGrantorStamps = HydrangeaLeaseGrantorStamps()

    var desiredRunning = false
    var desiredRevision: UInt64 = 0
    var nextGenerationID: UInt64 = 0
    var startingGenerationID: UInt64?
    var serverReconcileInFlight = false
    var serverTeardownInFlight = false
    var serverResetInFlight = false
    var committedServer: HydrangeaCommittedServer?
    var prefetchedIdentity: DeviceIdentity?
    /// Persistence-failure recovery and the run watchdog (Server/HydrangeaServerLifecycle.swift).
    var serverRecoveryPolicy = HydrangeaServerRecoveryPolicy.standard
    var serverRecovery: HydrangeaServerRecoveryState?
    var serverRecoveryEpoch: UInt64 = 0
    var serverFailureCleanup: HydrangeaServerFailureCleanup?
    var serverWatchdogTask: Task<Void, Never>?
    var serverDarkSince: ContinuousClock.Instant?

    var startingClientGenerationID: UInt64?
    var startingClientTask: Task<Void, Never>?
    /// The start in flight's lap recorder (nil outside `start()`): the reconcile and the
    /// committed-client start lap into it, `start()` prints the line once on its way out.
    var nodeStartLaps: HydrangeaNodeStartLaps?
    /// True while `startDetachingServerCommitFollowUp()` runs: the reconcile then leaves the
    /// server-commit follow-up to its caller instead of waiting for it.
    var startDetachesServerCommitFollowUp = false
    /// The detached tail of a server commit: the paired-devices refresh and the app's
    /// `nodeServerDidCommit` fold, both main-actor hops that used to sit on `start()`'s critical
    /// path. Awaited by whatever needs its result: `tearDownCommittedServer` (no late fold may
    /// land a dead lease after a stop), a following generation's follow-up (folds stay in
    /// generation order), `startSyncServer`'s tail (it reads `syncHost`, via
    /// `awaitServerCommitFollowUp()`), and every reconcile except a detached start's. See
    /// `launchServerCommitFollowUp`.
    var serverCommitFollowUp: Task<Void, Never>?
    /// The generation whose `nodeServerDidCommit` fold has landed (set in the turn the hook
    /// returns), and the generation whose client committed before that: the follow-up then
    /// schedules exactly one presence publication when the fold lands, so a card the client's
    /// commit published while `syncHost` was still nil is not the last word.
    var serverCommitFoldedGeneration: UInt64?
    var clientCommittedBeforeFoldGeneration: UInt64?
    /// How many follow-ups republished presence for that reason (the soak's `clientBeforeFold`,
    /// and what the tests count).
    var serverFoldPresenceRepublishCount = 0
    var committedClient: HydrangeaCommittedClient?
    var outboundPairingTasks: [UUID: Task<MeshPeer, Error>] = [:]
    var peerSnapshot: HydrangeaPeerSnapshot?
    var nextPeerSequence: UInt64 = 0
    var runnerPresenceByHost: [String: RunnerPresence] = [:]
    var runnerPresenceOriginByHost: [String: String] = [:]
    var runnerPresenceCursorByOrigin: [String: UInt64] = [:]
    var lastPublishedRunnerPresence: RunnerPresence?
    /// The launch-time durable runner-presence read in flight, nil once it has landed (or was
    /// dropped). It is NOT awaited by the client start: `runtime.start()` runs while it is parked
    /// and `applyPresenceSeed` merges it in when it lands (see `seedRunnerPresence`). Only the
    /// first outbound presence publish waits for it, bounded (`presenceSeedPublishBound`).
    var presenceSeedTask: Task<Void, Never>?
    /// The client generation `presenceSeedTask` reads for; a seed landing for any other
    /// generation is dropped.
    var presenceSeedGenerationID: UInt64?
    /// Callers of `publishPresenceNow` parked on the seed, resumed when it lands or their bound
    /// elapses (whichever is first).
    var presenceSeedWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Set when a publish went out after its bound elapsed with the seed still pending: the seed
    /// landing then republishes once (a no-op when nothing the card reads changed).
    var presencePublishedBeforeSeed = false
    /// Hosts the node folded from a LIVE source (a cast card, a tombstone, a catch-up reset's
    /// removal, its own published card) during the current client generation. The durable seed is
    /// older than all of them and skips every one (see `seedRunnerPresence`). Reset when a client
    /// generation starts.
    var presenceLiveTouchedHosts: Set<String> = []
    var presencePublishTask: Task<Void, Never>?
    /// The host's latest condition (AGENT_EVACUATION R2), nil until the source first reports.
    public internal(set) var hostCondition: HydrangeaHostCondition?
    var hostConditionTask: Task<Void, Never>?
    var lastGossipedRoster: MeshRosterPush?
    var chatStartedWaiters: [CorrelationIdentity: PendingCorrelation<WireChatStarted>] = [:]
    var projectCreatedWaiters: [CorrelationIdentity: PendingCorrelation<WireProjectCreated>] = [:]
    var currentReplicationGeneration: HydrangeaReplicationGeneration?

    // One dispatch scheduler owner across fresh placement and durable drains. Waiting operations
    // serialize instead of being dropped, and the check/set has no intervening suspension.
    var dispatchOperationHeld = false
    var dispatchOperationWaiters: [CheckedContinuation<Void, Never>] = []
    var dispatchDrainTask: Task<Void, Never>?

    // Rebalance scheduling is wholly actor-owned: one debounced timer, one live sweep, and
    // cooldown/in-flight state that no app task can race under node ownership.
    var rebalanceSweepTask: Task<Void, Never>?
    var rebalanceSweepInProgress = false
    var rebalanceLastAttempt: [SessionID: Date] = [:]
    var rebalancingSessions: Set<SessionID> = []

    // The explicit evacuation sweep (AGENT_EVACUATION R5): at most one run, its cancel request,
    // the ledger and the preferred refuges, plus the hub that fans its progress out.
    var evacuation = HydrangeaNodeEvacuationState()
    nonisolated let evacuationEventHub = HydrangeaEvacuationEventHub()

    var nextDurabilityProducerGenerationID: UInt64 = 0
    var activeDurabilityProducerGenerationID: UInt64?
    var durabilityProducerTask: Task<Void, Never>?
    var durabilityAnnouncementPumpTask: Task<Void, Never>?
    /// The producer start's two follow-ups that no longer hold `start()`: the lock-fence pump
    /// (`pumpLockFences`) and the full storage-snapshot publish that replaces the stale `.running`
    /// one. Both carry the producer epoch they started under and are cancelled by
    /// `stopDurabilityProducer`.
    var lockFencePumpTask: Task<Void, Never>?
    var durabilityDiagnosticsFollowUpTask: Task<Void, Never>?
    var pendingDurabilityAnnouncements:
        [HydrangeaDurabilityAnnouncementKey: HydrangeaDurabilityAnnouncement] = [:]
    /// Constructed on the first producer generation start under node durability ownership and
    /// memoized for the node's lifetime — the remote-session bindings it owns are the §17.5
    /// authorization records, and rebuilding it per generation would amnesty every in-flight
    /// remote session's origin. nil until then, which the lock routing reads as "fail closed".
    var lockAuthority: HydrangeaLockAuthority?
    var handledDurabilityAnnouncements: Set<HydrangeaDurabilityAnnouncementKey> = []
    static let garbageCollectionInterval: TimeInterval = 3600
    static let garbageCollectionInitialDelay: TimeInterval = 5 * 60
    static let garbageCollectionJitterWindow: UInt64 = 5 * 60
    var garbageCollectionState = HydrangeaGarbageCollectionScheduleState()

    var diagnosticState: HydrangeaServerState = .off
    var diagnosticActiveTransports: Set<ListenerTransport> = []
    var diagnosticRows: [HydrangeaTransportHealthRow] = []
    var diagnosticLastError: HydrangeaNodeFailure?
    var diagnosticOffReason: String?
    var diagnosticLastTeardownReason: String?
    var diagnosticLastTeardownAt: Date?
    var pairedDeviceSnapshot: [HydrangeaPairedDevice] = []
    var pairingWindowSnapshot: HydrangeaPairingWindow?
    var pairingWindowGenerationID: UInt64?
    var pendingInboundPairing: HydrangeaPendingInboundPairing?
    /// Whether this node's host `Welcome` advertises `canHoldGuests`. Always true in production
    /// (every node of this build applies the guest rules); a test seam so a node can stand in for
    /// a build that predates guests.
    var advertisesCanHoldGuests = true
    func setAdvertisesCanHoldGuestsForTesting(_ value: Bool) { advertisesCanHoldGuests = value }
    /// Grants other hosts issued to this node when it paired as a guest; local file under the
    /// persistence root (in memory when there is none). Never sent on the wire.
    /// Built on first use (a `lazy var` with an isolated initializer does not compile in an actor).
    var receivedGrantStore: HydrangeaReceivedGrantStore {
        if let existing = receivedGrantStoreStorage { return existing }
        let log = diagnosticsLog
        let clock = serverDependencies.clock
        let store = HydrangeaReceivedGrantStore.store(
            persistenceRoot: configuration.persistenceRoot,
            log: { message in
                log.append(subsystem: .client, message: message, at: clock.now())
            })
        receivedGrantStoreStorage = store
        return store
    }
    private var receivedGrantStoreStorage: HydrangeaReceivedGrantStore?
    var durabilityDiagnosticSnapshot = HydrangeaDurabilityDiagnostics(state: .off)
    var durabilityDiagnosticLastTickAt: Date?

    public init(configuration: Configuration, delegates: Delegates) throws {
        try Self.validate(configuration: configuration, delegates: delegates)
        self.init(
            uncheckedForTesting: configuration,
            delegates: delegates,
            serverDependencies: .live(
                hostObservation: delegates.hostObservation,
                hostControl: delegates.hostControl,
                appMessages: delegates.appMessages,
                liveViews: delegates.liveViews,
                persistenceRoot: configuration.persistenceRoot))
    }

    /// Shared by both public construction routes (the facade and the dependency-injected one).
    /// Only the internal `init(uncheckedForTesting:…)` skips it, so test harnesses can install
    /// partial runtimes.
    public static func validate(configuration: Configuration, delegates: Delegates) throws {
        if configuration.profile == .full, delegates.dispatch == nil {
            throw ConfigurationError.dispatchDelegateRequired(profile: configuration.profile)
        }
    }

    /// The app's dependency-injected construction route. Validates exactly like
    /// ``init(configuration:delegates:)``: a `.full` profile without a dispatch delegate throws.
    public init(
        configuration: Configuration,
        delegates: Delegates,
        serverDependencies: HydrangeaNodeServerDependencies
    ) throws {
        try Self.validate(configuration: configuration, delegates: delegates)
        self.init(
            uncheckedForTesting: configuration,
            delegates: delegates,
            serverDependencies: serverDependencies)
    }

    /// Unvalidated designated initializer. Internal: tests that intentionally build partial
    /// runtimes (no dispatch delegate under the `.full` profile, say) use this via
    /// `@testable import`; every public route validates first.
    init(
        uncheckedForTesting configuration: Configuration,
        delegates: Delegates,
        serverDependencies: HydrangeaNodeServerDependencies
    ) {
        // One rule for both construction routes (HYDRANGEA_SDK_DESIGN §5.5): the store-backed
        // transfer mirror source replaces whatever was injected, but only when a store was actually
        // borrowed. With no store the dependencies come back unchanged, so an injected
        // closure-backed source or `Empty…` keeps running untouched.
        var dependencies = serverDependencies.withNodeOwnedTransferMirrorSource()
        let eventChannel = AsyncStream<Event>.makeStream()
        let diagnosticsLog = HydrangeaNodeDiagnosticsLog()
        let durabilityRuntimeBox = HydrangeaDurabilityRuntimeBox()
        let durabilityAnnouncementIngress = HydrangeaDurabilityAnnouncementIngress()
        let transferClaimAuthority = HydrangeaTransferClaimAuthority()
        // Created beside the session claim authority because they are two halves of one order:
        // this is the outer lock, and the durability runtime, replication producer and transfer
        // engine below all receive this same instance rather than making their own.
        let projectMutationFence = HydrangeaProjectMutationFence()
        dependencies.durabilityRuntimeFactory.projectMutationFence = projectMutationFence
        let persistenceCoordinator = HydrangeaPersistenceCoordinator(
            runtime: dependencies.persistenceRuntime,
            settingsConsumer: { [durabilityRuntimeBox] snapshot in
                await durabilityRuntimeBox.updatePolicy(HydrangeaDurabilityPolicy(snapshot))
            })
        let initialDiagnostics = HydrangeaServerDiagnostics(
            state: .off,
            enabledTransports: configuration.transports.enabled,
            activeTransports: [],
            transportRows: [],
            pairedDevices: [])
        let initialClientDiagnostics = HydrangeaClientDiagnostics(
            state: .off,
            peerCount: 0)
        let initialDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(state: .off)
        self.configuration = configuration
        self.delegates = delegates
        self.serverDependencies = dependencies
        self.persistenceCoordinator = persistenceCoordinator
        self.diagnosticsLog = diagnosticsLog
        self.diagnostics = HydrangeaDiagnostics(
            initialSnapshot: initialDiagnostics,
            initialClientSnapshot: initialClientDiagnostics,
            initialDurabilitySnapshot: initialDurabilityDiagnostics,
            initialGarbageCollectionSnapshot: HydrangeaGarbageCollectionDiagnostics(
                mode: dependencies.garbageCollectionMode,
                intervalSeconds: Self.garbageCollectionInterval),
            durabilityRuntimeBox: durabilityRuntimeBox,
            persistenceCoordinator: persistenceCoordinator,
            dispatchStore: delegates.dispatch?.dispatchStore,
            sessionDiagnosticsProvider:
                delegates.dispatch as? any HydrangeaSessionDiagnosticsProviding,
            hostObservation: delegates.hostObservation)
        self.events = eventChannel.stream
        self.eventsContinuation = HydrangeaNodeEventContinuation(
            downstream: eventChannel.continuation,
            diagnosticsLog: diagnosticsLog,
            now: dependencies.clock.now)
        self.durabilityRuntimeBox = durabilityRuntimeBox
        self.durabilityAnnouncementIngress = durabilityAnnouncementIngress
        self.transferClaimAuthority = transferClaimAuthority
        self.projectMutationFence = projectMutationFence
        let drills = configuration.drills.map {
            HydrangeaDrillController(options: $0, clock: dependencies.clock)
        }
        self.drills = drills
        // C3 N6: the engine is built before the trace, so its trace hooks go through a bridge that
        // is bound to the trace once it exists (beside `traceAnnouncer.bind(self)` below).
        let traceTransfer = HydrangeaNodeTraceTransferBridge()
        self.traceTransferBridge = traceTransfer
        self.transferEngine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: HydrangeaNodeStepHandoffPayloads.wrap(
                delegates.transferPayloads, stepHandoff: delegates.effectiveStepHandoff),
            // The `cutAt` fault point sees each 2PC step as a write through this seam; with
            // drills off the engine keeps the persistence it was given.
            persistence: drills.map { (controller) -> any HydrangeaTransferPersistence in
                HydrangeaDrillTransferPersistence(
                    wrapping: dependencies.transferPersistence, drills: controller)
            } ?? dependencies.transferPersistence,
            repository: HydrangeaStagedLaneYieldingRepository(wrapping: dependencies.transferRepository, yield: standbyAssignments.stagedLaneYield),
            transport: dependencies.transferTransport,
            mirrorSource: dependencies.transferMirrorSource,
            claimAuthority: transferClaimAuthority,
            claimProjection: HydrangeaNodeTransferClaimProjection(
                downstream: dependencies.transferClaimProjection,
                events: eventChannel.continuation),
            projectFence: projectMutationFence,
            // Re-asked per operation, never cached: a session that has left one project is not
            // still fenced under it. Lock contexts answer first because they are the live,
            // lock-relevant view — but they are deliberately capturable-only, and a session
            // being transferred is exactly the one they drop. So a miss there is not an answer:
            // fall through to the persisted retention inventory, which carries every project's
            // sessions, the archived and the moving ones included. Without that second lookup an
            // ordinary in-process outbound transfer reads as unattributable and fails periodic
            // capture closed for every project on the host.
            resolveSessionProjectUUID: { [durability = delegates.durability] sessionID in
                let contexts = await durability.lockContexts()
                for context in contexts {
                    guard let project = context.project else { continue }
                    if context.sessions.contains(where: { $0.sessionID == sessionID.rawValue }) {
                        return project.uuid
                    }
                }
                for inventory in await durability.retentionInventory()
                where inventory.sessions.contains(where: { $0.sessionID == sessionID.rawValue }) {
                    return inventory.projectUUID
                }
                return nil
            },
            stagingRoot: dependencies.transferStagingRoot,
            now: dependencies.clock.now,
            traceHandoff: { [traceTransfer] lease in
                await traceTransfer.handoff(sessionID: lease.record.sessionID)
            },
            traceAdopt: { [traceTransfer] sessionID, head in
                await traceTransfer.adopt(head, sessionID: sessionID)
            }))
        self.durabilityPort = HydrangeaNodeDurabilityPort(
            runtimeBox: durabilityRuntimeBox)
        // C3: one trace store (the `hydrangea-trace/` sibling root), shared by the producer and the
        // replication, whose keys resolve from the durability runtime's custody once installed.
        let traceKeyring = HydrangeaTraceKeyring()
        let traceAnnouncer = HydrangeaNodeTraceAnnouncer()
        self.traceAnnouncer = traceAnnouncer
        let traceStore = HydrangeaTraceStore(
            shardStoreRoot: configuration.durabilityStoreRoot,
            keyProvider: traceKeyring.keyProvider)
        let traceReplication = HydrangeaNodeTraceReplication(
            store: traceStore, keyring: traceKeyring, now: dependencies.clock.now)
        durabilityRuntimeBox.traceReplication.install(traceReplication)
        self.traceReplication = traceReplication
        self.trace = HydrangeaNodeTrace(
            configuration: .init(
                enabled: configuration.traceEnabled,
                durabilityStoreRoot: configuration.durabilityStoreRoot),
            store: traceStore, keyring: traceKeyring,
            dependencies: .init(
                resolveSession: { [durability = delegates.durability] sessionID in
                    await Self.traceSessionContext(sessionID, durability: durability)
                },
                resolveKeys: { [durabilityRuntimeBox] in
                    guard let custody = await durabilityRuntimeBox.withRuntime({
                        await $0.hydrangeaService?.custody
                    }) ?? nil else { return nil }
                    return { custody.key(for: $0) }
                },
                ownerDeviceID: { [provider = dependencies.ownerDeviceIDProvider] in
                    provider.value()
                },
                legacySource: delegates.traceLegacySource,
                onHeadAdvanced: { [traceAnnouncer] head in await traceAnnouncer.announce(head) },
                nowMs: { [clock = dependencies.clock] in
                    UInt64((clock.now().timeIntervalSince1970 * 1_000).rounded(.down))
                },
                sleep: dependencies.clock.sleep))
        self.diagnostics.installNodeProvider(
            projectName: { [durability = delegates.durability] projectUUID in
                let projects = await durability.projectInputs()
                return projects.first { $0.uuid == projectUUID }?.displayName
            },
            diagnosticsLog: diagnosticsLog)
        self.installLiveDiagnosticsProvider {
            [transferPersistence = dependencies.transferPersistence] in
            let locks = (try? await transferPersistence.allActiveTransfers()) ?? []
            return locks.compactMap { lock in
                guard let direction = TransferDiagnostic.Direction(
                        rawValue: lock.direction.rawValue),
                      let status = TransferDiagnostic.Status(rawValue: lock.state.rawValue)
                else { return nil }
                return TransferDiagnostic(
                    transferID: lock.transferID,
                    sessionID: lock.sessionID,
                    direction: direction,
                    peerDeviceID: lock.peerDeviceID,
                    status: status,
                    createdAt: lock.createdAt,
                    updatedAt: lock.updatedAt)
            }
        }
        // The trace announces through the node once it exists, and starts now so a crash's journals
        // seal and the legacy import runs at launch (both no-ops while the trace is off).
        traceAnnouncer.bind(self)
        traceTransferBridge.bind(trace)
        trace.startIfNeeded()
    }

    nonisolated static var transferDiagnosticDirectionSourceRawValues: Set<String> {
        Set(TransferDirection.allCases.map(\.rawValue))
    }

    nonisolated static var transferDiagnosticStatusSourceRawValues: Set<String> {
        Set(SessionTransferState.allCases.map(\.rawValue))
    }

    /// Idempotent and single-flight. Failures are reported through diagnostics.
    public func start() async {
        await performStart(detachingServerCommitFollowUp: false)
    }

    /// `start()` for the app's launch path: the same start, but it returns once the server is
    /// serving and the client is committed, not once the app has folded the server lease. The
    /// paired-devices refresh and the app's `nodeServerDidCommit` fold (two main-actor hops) run
    /// as a detached follow-up beside the client start; the 1033 soak held `start()` 18 s behind
    /// them while the main actor was saturated. A caller that reads what the fold installs
    /// (`syncHost`, `syncPairedStore`, the paired list) calls `awaitServerCommitFollowUp()` first.
    public func startDetachingServerCommitFollowUp() async {
        await performStart(detachingServerCommitFollowUp: true)
    }

    private func performStart(detachingServerCommitFollowUp detaching: Bool) async {
        // Memory attribution: a footprint peak while the node comes up names it.
        let startTask = HydrangeaActiveTasks.shared.begin("node-start")
        defer { HydrangeaActiveTasks.shared.end(startTask) }
        // The 1033 soak's nodeStart=20163 ms named no phase: one line, once per start, says
        // which await held it (`HydrangeaNodeStartLaps`).
        let laps = HydrangeaNodeStartLaps()
        nodeStartLaps = laps
        startDetachesServerCommitFollowUp = detaching
        defer {
            if nodeStartLaps === laps {
                nodeStartLaps = nil
                startDetachesServerCommitFollowUp = false
            }
            // The line waits for the detached presence read (bounded), so it names the read's
            // SQL and wait; `total` is frozen here, so the wait does not inflate it.
            logNodeStartLaps(laps)
        }
        if !desiredRunning {
            desiredRunning = true
            desiredRevision &+= 1
        }
        startServerWatchdog()
        startHostConditionSubscription()
        startEvacuationTriggers()
        await resuscitationMonitor?.start()
        laps.lap("monitor")
        await startConvergence()
        laps.lap("convergence")
        await startLanes()
        laps.lap("lanes")
        await startWorkspaceLeases()
        laps.lap("workspaceLeases")
        guard committedServer == nil else {
            if !detaching { await serverCommitFollowUp?.value }
            return
        }
        // The reconcile reads `startDetachesServerCommitFollowUp`: detached, it leaves the
        // server-commit follow-up running beside the client start and returns without it; every
        // other reconcile (a restart, a recovery, a stop's re-reconcile, a plain `start()`)
        // waits for it, so each returns with the lease folded.
        await reconcileServerIfNeeded()
        try? await persistenceCoordinator.synchronizeSettingsConsumer()
        laps.lap("settingsConsumer")
    }

    /// Returns once the server-commit follow-up in flight (the paired-devices refresh and the
    /// app's `nodeServerDidCommit` fold) has finished; at once when there is none.
    /// `startDetachingServerCommitFollowUp()` does not wait for it, so a caller that reads what
    /// the fold installs (`syncHost`, `syncPairedStore`, the paired list) waits here.
    public func awaitServerCommitFollowUp() async {
        await serverCommitFollowUp?.value
    }

    /// Invalidates the active generation, closes pairing fail-closed, and drains its resources.
    /// The node's background work (the persistence-failure recovery and the run watchdog) is
    /// cancelled here and starts no preparation afterwards; this returns only once every
    /// preparation that work started or joined has finished its whole transaction, and the
    /// recovery loop has ended unless it is inside its reconcile, which can wait on a transport
    /// login. No primary-document, marker or journal write of theirs lands after this returns,
    /// so a storage relocation may move the store at once. A preparation that a caller's own
    /// `start()`, `restartTransports(_:cause:)` or `resetIdentityAndPairings()` is running stays
    /// that caller's to await.
    public func stop() async {
        // Run intent goes first, before anything here awaits: a reconcile or a recovery attempt
        // that resumes during the awaits below sees it and starts nothing, and a failure's
        // cleanup in flight is fenced off (`endServerRecoveryForStop`).
        desiredRunning = false
        desiredRevision &+= 1
        startingGenerationID = nil
        stopServerWatchdog()
        let recoveryLoop = endServerRecoveryForStop()
        persistenceCoordinator.revokeServing()
        await resuscitationMonitor?.stop()
        await convergenceService?.stop()
        await laneService?.stop()
        await stopWorkspaceLeases()
        cancelDispatchScheduling()
        await stopEvacuationTriggers()
        stopHostConditionSubscription()
        await stopDurabilityProducer()
        await closePairingState(reason: .serverStopped, cancelHostSecret: true)
        await tearDownCommittedServer(reason: .stop, publishOff: true)
        await persistenceCoordinator.drainBackgroundPreparations()
        await recoveryLoop?.value
        if desiredRunning { await reconcileServerIfNeeded() }
    }

    /// Install after supplying ledger/mirror evidence and an atomic activation adapter.
    /// Final activation shares the node's session writer lane with transfers and captures;
    /// reconstruction ports retain their existing project-then-session lease ordering.
    /// `pathSamples` feeds the low-latency detection tier (thresholds from
    /// `configuration.subSecondDetection`); by default it is the node's own
    /// `HydrangeaMeshPathSampleSource` over live LAN pong timing, so the tier is live in production.
    public func installResuscitationMonitor(
        localDeviceID: String, environment: HydrangeaResuscitationMonitorEnvironment,
        resuscitator: HydrangeaSessionResuscitator,
        activation: any HydrangeaResuscitationActivationPersistence,
        pathSamples: (any HydrangeaPathSampleSource)? = nil
    ) async {
        await resuscitationMonitor?.stop()
        let monitor = HydrangeaResuscitationMonitor(
            localDeviceID: localDeviceID, clock: serverDependencies.clock,
            policy: configuration.resuscitationPolicy, environment: environment,
            subSecond: HydrangeaSubSecondDetection(
                parameters: configuration.subSecondDetection,
                source: pathSamples ?? HydrangeaNodePathSampleSource(node: self)),
            drills: drills,
            restore: { [transferClaimAuthority] candidate, evidence, validate in
                _ = try await resuscitator.resuscitateAutomatically(
                    candidate, activation: activation, claimAuthority: transferClaimAuthority,
                    ownerEvidence: evidence, validate: validate)
                return SessionOwnership.claim(by: localDeviceID, over: candidate.ownership)
            })
        resuscitationMonitor = monitor
        if desiredRunning { await monitor.start() }
    }

    public func setResuscitationPolicy(_ policy: HydrangeaResuscitationPolicy) async {
        configuration.resuscitationPolicy = policy
        await resuscitationMonitor?.setPolicy(policy)
    }

    /// Atomically replaces the desired transport value and reconciles to a fresh generation.
    /// `cause` names who asked (a settings change, relay enforcement) in the teardown log and
    /// `HydrangeaServerDiagnostics.lastTeardownReason`; nil records the selection change itself.
    public func restartTransports(_ selection: TransportSelection, cause: String? = nil) async {
        guard configuration.transports != selection else {
            if desiredRunning, committedServer == nil { await reconcileServerIfNeeded() }
            return
        }
        let previous = configuration.transports
        configuration.transports = selection
        desiredRevision &+= 1
        startingGenerationID = nil
        await closePairingState(reason: .serverRestarted, cancelHostSecret: true)
        await tearDownCommittedServer(
            reason: .restartTransports(cause: cause
                ?? "\(Self.describe(previous)) -> \(Self.describe(selection))"),
            publishOff: false)
        if desiredRunning { await reconcileServerIfNeeded() }
    }

    public func openPairingWindow() async throws -> HydrangeaPairingWindow {
        try await openServerPairingWindow()
    }

    public func closePairingWindow(id: UUID) async {
        guard pairingWindowSnapshot?.id == id else { return }
        await closePairingState(reason: .pairingWindowClosed, cancelHostSecret: true)
        await refreshPairedDevices()
    }

    public func respondToInboundPairing(_ response: HydrangeaInboundPairingResponse) async {
        guard pendingInboundPairing?.request.requestID == response.requestID else { return }
        await resolveInboundPairing(
            resolution: response.resolution,
            reason: response.approved ? .approved : .declined)
    }

    /// Replaces a pinned guest's grant with `terms` at the next revision, signed by this node, and
    /// gossips the roster to peers that hold guests. Refused unless the device is a pinned guest
    /// and this node is a member Mac (`HydrangeaGuestGrantError`). Revocation stays
    /// `revokePairedDevice(id:)` (a tombstone). Returns the new signed grant.
    @discardableResult
    public func updateGuestGrant(
        deviceID: String,
        terms: GuestGrantTerms
    ) async throws -> GuestGrant {
        try await updateNodeGuestGrant(deviceID: deviceID, terms: terms)
    }

    /// The grants hosts issued to this node when it paired as a guest, sorted by host device ID.
    /// Local only: read from `<persistenceRoot>/received-grants.json`, never sent on the wire.
    public func receivedGrants() async -> [GuestGrant] {
        await receivedGrantStore.all()
    }

    /// Pairs with the node behind `code`, asking it for guest rights. `requestedGrants` rides the
    /// pairing `Hello`; with `requireGuestHolder`, a host whose `Welcome` lacks `canHoldGuests` is
    /// refused with `PeerPairError.hostCannotHoldGuests` before this node stores anything. A
    /// guest's grant arrives in the host's `Welcome` and is kept (see `receivedGrants()`).
    public func joinMesh(
        with code: String,
        requestedGrants: [DeviceGrant]?,
        requireGuestHolder: Bool = false
    ) async throws -> MeshPeer {
        try await joinNodeMesh(
            with: code,
            requestedGrants: requestedGrants,
            requireGuestHolder: requireGuestHolder)
    }

    public func pairedDevices() async -> [HydrangeaPairedDevice] {
        if currentCommittedServer() != nil { await refreshPairedDevices() }
        return pairedDeviceSnapshot
    }

    @discardableResult
    public func revokePairedDevice(id: String) async -> Bool {
        await revokeNodePairedDevice(id: id)
    }

    public func resetIdentityAndPairings() async throws {
        guard await persistenceCoordinator.requireVerified(.hostIdentity, .pairedDevices) else {
            throw HydrangeaPersistenceError.notPrepared([.hostIdentity, .pairedDevices])
        }
        guard !serverResetInFlight else { return }
        desiredRevision &+= 1
        startingGenerationID = nil
        serverResetInFlight = true
        await stopDurabilityProducer()
        serverDependencies.ownerDeviceIDProvider.invalidate()
        await closePairingState(reason: .serverRestarted, cancelHostSecret: true)
        let previousStore = committedServer?.store
        await tearDownCommittedServer(reason: .identityReset, publishOff: false)

        do {
            try await persistenceCoordinator.resetIdentityAndPairings()
            if !serverDependencies.pairedStoreFactory.persistenceCoordinatorOwned {
                let store = previousStore ?? serverDependencies.pairedStoreFactory.makeStore(
                    serverDependencies.pairedStoreURL)
                await serverDependencies.pairedStoreFactory.resetStore(
                    serverDependencies.pairedStoreURL, store)
            }
            if !serverDependencies.identityLoader.persistenceCoordinatorOwned {
                await serverDependencies.identityLoader.reset()
            }
        } catch {
            serverResetInFlight = false
            throw error
        }
        pairedDeviceSnapshot = []
        await publishServerDiagnostics(
            state: .off,
            activeTransports: [],
            rows: [],
            lastError: nil,
            offReason: "identity reset")
        eventsContinuation.yield(.pairedDevicesChanged([]))
        await serverDependencies.migrationHook.nodePairedDevicesChanged([])
        peerSnapshot = nil
        nextPeerSequence = 0
        lastGossipedRoster = nil

        serverResetInFlight = false
        if desiredRunning {
            await reconcileServerIfNeeded()
        }
    }
}

struct HydrangeaNodeEventContinuation: Sendable {
    private let downstream: AsyncStream<HydrangeaNode.Event>.Continuation
    private let diagnosticsLog: HydrangeaNodeDiagnosticsLog
    private let now: @Sendable () -> Date

    init(
        downstream: AsyncStream<HydrangeaNode.Event>.Continuation,
        diagnosticsLog: HydrangeaNodeDiagnosticsLog,
        now: @escaping @Sendable () -> Date
    ) {
        self.downstream = downstream
        self.diagnosticsLog = diagnosticsLog
        self.now = now
    }

    func yield(_ event: HydrangeaNode.Event) {
        diagnosticsLog.append(event, at: now())
        downstream.yield(event)
    }
}

public extension HydrangeaNode {
    func transferSession(_ request: TransferRequest) async throws -> TransferResult {
        return try await transferSessionWithStepHandoff(request)
    }

    func recoverInterruptedTransfers() async -> [TransferRecoverableInboundTransfer] {
        return await transferEngine.recoverInterruptedTransfers()
    }

    func recoverableInboundTransfers() async -> [TransferRecoverableInboundTransfer] {
        return await transferEngine.recoverableInboundTransfers()
    }

    func activateRecoveredTransfer(_ transferID: String) async throws {
        try await transferEngine.activateRecoveredTransfer(transferID)
    }

    func discardRecoveredTransfer(_ transferID: String) async throws {
        try await transferEngine.discardRecoveredTransfer(transferID)
    }

    /// Interactive open: promote one session's mirror fetch ahead of speculative work and return
    /// once it has settled (HYDRANGEA_SDK_DESIGN §5.5). Returns immediately when this route does not
    /// own mirroring, which is what lets the app call it unconditionally and keep its own path.
    func prioritizeMirror(_ request: HydrangeaMirrorPrioritizeRequest) async {
        guard let policy = currentCommittedClient()?.mirrorPolicy else { return }
        await policy.prioritize(TranscriptSyncCoordinator.SessionRef(
            sessionID: request.sessionID,
            lastSeq: request.lastSeq,
            revertEpoch: request.revertEpoch,
            archived: request.archived,
            ownerDeviceID: request.ownerDeviceID))
    }
}

/// What the app knows about a session it is opening, in node-facade terms. Deliberately its own
/// DTO rather than the coordinator's `SessionRef`: the mirror package stays an implementation
/// detail of the node, so the app never needs to import or link it.
public struct HydrangeaMirrorPrioritizeRequest: Sendable, Equatable {
    public let sessionID: SessionID
    public let lastSeq: UInt64
    public let revertEpoch: UInt64?
    public let archived: Bool
    public let ownerDeviceID: String

    public init(
        sessionID: SessionID,
        lastSeq: UInt64,
        revertEpoch: UInt64?,
        archived: Bool,
        ownerDeviceID: String
    ) {
        self.sessionID = sessionID
        self.lastSeq = lastSeq
        self.revertEpoch = revertEpoch
        self.archived = archived
        self.ownerDeviceID = ownerDeviceID
    }
}

extension HydrangeaNode {
    public func receiveTransferOffer(
        _ offer: TransferOffer, from deviceID: String
    ) async -> [HostMsg] {
        // A host that has published `departing` (R8) takes no new sessions: its own card, folded
        // locally, or the notice it is about to publish.
        let selfHostID = serverDependencies.ownerDeviceIDProvider.value()
        let departing = evacuation.departure != nil
            || selfHostID.flatMap { runnerPresenceByHost[$0]?.departing } != nil
        return await transferEngine.receiveOffer(
            offer, from: deviceID, localHostDeparting: departing)
    }

    public func receiveTransferChunk(_ chunk: TransferChunk) async -> [HostMsg] {
        await transferEngine.receiveChunk(chunk)
    }

    public func receiveTransferCommit(_ transferID: String) async -> [HostMsg] {
        await transferEngine.receiveCommit(transferID)
    }

    public func receiveTransferCancel(_ transferID: String) async {
        await transferEngine.receiveCancel(transferID)
    }
}

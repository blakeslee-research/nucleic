import Foundation
import HydrangeaProtocol

// The container manager's recovery vocabulary and the ports it reaches engines and the host through
// (C1 W5, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.2): the attached-run registrations and
// restart outcomes of the shared-container health protocol, the turn-activity records it correlates,
// the engine's independent emergency lane, the spawn-timeout evidence the host publishes, and the
// kernel-gate attach on start. They moved here with their shapes unchanged so the manager names no
// type of the app that embeds it.

/// Identity of one live VM generation's retained emergency lane. `handleID` keeps identities
/// unique even when a newly allocated container restarts its public counter at zero.
public struct ContainerEmergencyGeneration: Sendable, Hashable {
    public let generation: UInt64
    public let handleID: UUID

    public init(generation: UInt64, handleID: UUID) {
        self.generation = generation
        self.handleID = handleID
    }
}

/// Opaque token for one run attached to an exact retained VM generation.
public struct ContainerAttachedRunRegistration: Sendable, Hashable {
    public let id: UUID
    public let containerName: String
    public let generation: ContainerEmergencyGeneration

    public init(id: UUID, containerName: String, generation: ContainerEmergencyGeneration) {
        self.id = id
        self.containerName = containerName
        self.generation = generation
    }
}

/// Generation-scoped, retryable outcome delivered before an automatic emergency replacement.
public struct ContainerRestartOutcome: Sendable {
    public let containerName: String
    public let generation: UInt64
    public let handleID: UUID
    public let registrationID: UUID
    public let activityEpoch: UInt64?
    public let message: String

    public init(
        containerName: String, generation: UInt64, handleID: UUID, registrationID: UUID,
        activityEpoch: UInt64?, message: String
    ) {
        self.containerName = containerName
        self.generation = generation
        self.handleID = handleID
        self.registrationID = registrationID
        self.activityEpoch = activityEpoch
        self.message = message
    }
}

/// The four transport/control milestones published by an attached container turn. Timestamps use
/// `DispatchTime` uptime nanoseconds so wall-clock changes cannot manufacture or hide silence.
public enum ContainerTurnActivityKind: String, Sendable {
    case rawOutput
    case decodedEvent
    case pendingControl
    case modelStreamOpen
}

/// Diagnostic snapshot captured when one expected-activity lease expires. `expectedActivity`
/// identifies what should have progressed; `lastEvent` identifies what actually progressed last.
public struct ContainerTurnActivityRecord: Sendable {
    public let activityEpoch: UInt64
    public let rawOutputAtNanos: UInt64?
    public let decodedEventAtNanos: UInt64?
    public let pendingControlAtNanos: UInt64?
    public let modelStreamOpenAtNanos: UInt64?
    public let lastEvent: ContainerTurnActivityKind
    public let expectedActivity: ContainerTurnActivityKind
    public let silenceOnsetNanos: UInt64
    public let leaseExhaustedAtNanos: UInt64

    public init(
        activityEpoch: UInt64, rawOutputAtNanos: UInt64?, decodedEventAtNanos: UInt64?,
        pendingControlAtNanos: UInt64?, modelStreamOpenAtNanos: UInt64?,
        lastEvent: ContainerTurnActivityKind, expectedActivity: ContainerTurnActivityKind,
        silenceOnsetNanos: UInt64, leaseExhaustedAtNanos: UInt64
    ) {
        self.activityEpoch = activityEpoch
        self.rawOutputAtNanos = rawOutputAtNanos
        self.decodedEventAtNanos = decodedEventAtNanos
        self.pendingControlAtNanos = pendingControlAtNanos
        self.modelStreamOpenAtNanos = modelStreamOpenAtNanos
        self.lastEvent = lastEvent
        self.expectedActivity = expectedActivity
        self.silenceOnsetNanos = silenceOnsetNanos
        self.leaseExhaustedAtNanos = leaseExhaustedAtNanos
    }
}

/// Evidence sources which may request independent probes but cannot directly satisfy the
/// emergency-replacement quorum. The cross-session correlator reports through the manager.
public enum ContainerGenerationEvidence: Sendable {
    case crossSessionSilence(containerName: String, generation: UInt64?)
}

/// One liveness RPC on a freshly dialed guest channel.
public enum FreshChannelPingResult: Sendable {
    case responsive
    case failed(String)
    /// The generation asked about is no longer the live one.
    case staleGeneration
}

/// A container VM generation that stopped without the host asking it to: the hypervisor process
/// crashed, the guest powered itself off, or the guest kernel panicked. The engine has already
/// retired the generation when this is published, so the next start creates a fresh VM; every run
/// still attached to it is gone. `containerName` is the name the engine runs it under.
public struct ContainerVMStopEvent: Sendable {
    public let containerName: String
    public let generation: ContainerEmergencyGeneration
    /// The hypervisor's account of the stop, in its own words (for diagnostics and the message the
    /// interrupted runs show).
    public let reason: String
    public let occurredAt: Date
    /// Call once every attached run has been told. Until then (bounded by the engine), the dead
    /// generation's process handles hold back their exit, so a run settles on the subscriber's
    /// message rather than on a bare failed-wait status.
    public let acknowledge: @Sendable () -> Void

    public init(
        containerName: String, generation: ContainerEmergencyGeneration, reason: String,
        occurredAt: Date, acknowledge: @escaping @Sendable () -> Void
    ) {
        self.containerName = containerName
        self.generation = generation
        self.reason = reason
        self.occurredAt = occurredAt
        self.acknowledge = acknowledge
    }
}

/// An engine's independent recovery lane for a confirmed-dead container (C1 W5): lock-backed reads
/// and a hard stop that never queue behind the engine's own lifecycle work, which may itself be
/// wedged. The manager drives its emergency-replacement quorum through this; an engine without one
/// (no retained VM handle) simply does not conform, and the quorum never fires for it.
public protocol ContainerEmergencyLane: ContainerWorkspaceEngine {
    /// Every generation that stops on its own from now on, already retired by the engine. Unlike
    /// the quorum's evidence this needs no correlation: the hypervisor reported the stop. Each call
    /// returns a new subscription. Default: an engine that cannot observe stops publishes none.
    func unexpectedStops() async -> AsyncStream<ContainerVMStopEvent>
    /// The current retained identity for `name`; no guest RPC.
    func emergencyGeneration(name: String) -> ContainerEmergencyGeneration?
    /// One liveness RPC on a brand-new channel, bounded by `deadline` per step.
    func freshChannelPing(
        name: String, generation: ContainerEmergencyGeneration, deadline: Duration
    ) async -> FreshChannelPingResult
    /// Request the hard stop of exactly `generation`; `false` when it is not the live one.
    func requestEmergencyStop(name: String, generation: ContainerEmergencyGeneration) -> Bool
    /// Wait for a requested hard stop to complete, up to `deadline`.
    func waitForEmergencyStop(
        name: String, generation: ContainerEmergencyGeneration, deadline: ContinuousClock.Instant
    ) async -> Bool
    /// Drop the engine's bookkeeping for a stopped (or, with `force`, abandoned) generation, so a
    /// restart creates a fresh one.
    func retireEmergencyGeneration(
        name: String, generation: ContainerEmergencyGeneration, force: Bool
    ) async -> Bool
}

extension ContainerEmergencyLane {
    public func unexpectedStops() async -> AsyncStream<ContainerVMStopEvent> {
        AsyncStream { $0.finish() }
    }
}

/// A container agent spawn that overran a phase deadline, as the host's spawn watchdog reports it.
/// Evidence for the emergency-replacement quorum's spawn half.
public struct ContainerSpawnTimeoutEvent: Sendable {
    public let attemptID: UUID
    public let containerName: String
    /// The engine generation the attempt ran against; `nil` when it never reached one.
    public let generation: UInt64?
    /// The phase that overran, in the host's words (for diagnostics only).
    public let phase: String
    public let occurredAt: Date

    public init(
        attemptID: UUID, containerName: String, generation: UInt64?, phase: String,
        occurredAt: Date
    ) {
        self.attemptID = attemptID
        self.containerName = containerName
        self.generation = generation
        self.phase = phase
        self.occurredAt = occurredAt
    }
}

/// Where the manager hears about spawn timeouts. Subscribed once, lazily, on first use.
public protocol ContainerSpawnTimeoutSource: Sendable {
    func spawnTimeouts() async -> AsyncStream<ContainerSpawnTimeoutEvent>
}

/// The kernel gate's attach on start (C1 W5): called on every successful start with the logical
/// spec and the physical name the engine runs it under, so the host's gate coordinator can push its
/// policy to that VM generation. Idempotent per generation on the host's side. Until the gate core
/// moves into the SDK (W3), the host reaches its own engine's gate transport from here.
public protocol ContainerGateAttachment: Sendable {
    func containerStarted(_ spec: ContainerSpec, physicalName: String) async
}

/// One container the manager has materialized during this run: its stable logical name, the
/// physical name the engine runs it under (randomized for shared control containers), and whether
/// it is running now (C1 plan §5.4: the app's inventory rows are built from this).
public struct WorkspaceInventoryEntry: Sendable, Equatable {
    public let logicalName: String
    public let physicalName: String
    public let running: Bool

    public init(logicalName: String, physicalName: String, running: Bool) {
        self.logicalName = logicalName
        self.physicalName = physicalName
        self.running = running
    }
}

private enum CancellingTimeoutResult<Value: Sendable>: Sendable {
    case value(Value?)
    case timedOut
}

/// Structured timeout for cancellable boundary work. Unlike a detached timeout helper, this cancels
/// the losing child and does not return until cancellation/deadline handling has ended that child.
public func withCancellingTimeout<Value: Sendable>(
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

/// ``withCancellingTimeout(until:operation:)`` with a relative budget; a non-positive budget runs
/// `operation` unbounded.
public func withCancellingTimeout<Value: Sendable>(
    _ seconds: TimeInterval,
    operation: @escaping @Sendable () async -> Value?
) async -> Value? {
    guard seconds > 0 else { return await operation() }
    let nanos = Int64(min(seconds * 1_000_000_000, Double(Int64.max)))
    return await withCancellingTimeout(
        until: ContinuousClock.now.advanced(by: .nanoseconds(nanos)), operation: operation)
}

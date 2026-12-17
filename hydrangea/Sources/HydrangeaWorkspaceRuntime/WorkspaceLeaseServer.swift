import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces

public enum WorkspaceLeaseRuntimeError: Error, Sendable, Equatable {
    case checkoutUnavailable(SessionID)
    case invalidWorktree
}

/// Grantor's local-provider bridge. A worktree lease whose checkout is already there (the grantor
/// follows the session's lane as its standby, or for an earlier lease) is acquired at once with
/// the checkout mounted: the prepared checkout (C5 P8), and the grant carries the provider's own
/// hold. Otherwise acquisition is deferred: publishing the grant starts the forward lane, whose
/// reset must finish before the guest can mount its checkout; the grantor then calls `prepare` as
/// soon as the lane reports the checkout, and the first command acquires only if that has not
/// happened (or failed).
public actor WorkspaceLeaseServer: WorkspaceLeaseServing {
    public nonisolated let leasableClasses: Set<WorkspaceClass>
    private let resolver: any WorkspaceLeaseSpecResolver
    private let provider: @Sendable (WorkspaceClass) -> (any WorkspaceExecProvider)?
    private let checkout: @Sendable (SessionID) async -> URL?
    private struct Entry {
        let offer: WorkspaceLeaseOffer
        let resolution: WorkspaceLeaseResolution
        let provider: any WorkspaceExecProvider
        var local: WorkspaceLease?
        var acquiring: Task<WorkspaceLease, Error>?
        /// The capacity a deferred hold reserved (OPT-0.7.3). The deferred acquire presents it, and
        /// a successful one turns it into the provider's hold (it is gone from here then); a failed
        /// one leaves it (the first command retries); releasing the lease gives it back.
        var reservation: (any WorkspaceCapacityReserving)?
    }
    private var entries: [UUID: Entry] = [:]
    private var runFactory: (any WorkspaceRunBackendFactory)?

    /// Install the host's plugin backend factory before serving run leases.
    public func configureRuns(_ factory: any WorkspaceRunBackendFactory) { runFactory = factory }

    public func run(_ request: LeaseRunRequest, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        guard let entry = entries[lease.id], let factory = runFactory else {
            throw WorkspaceLeaseRefusalError(.workspaceFailed, detail: "Run leases are not configured")
        }
        let local = try await acquired(lease)
        guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        let workdir = entry.offer.spec.worktree?.guestPath ?? entry.offer.spec.workdir ?? "/"
        let workspaces = WorkspaceRunLeaseExec(provider: entry.provider, lease: local, workdir: workdir)
        return try WorkspaceRunLeaseProcess(request: request, lease: local,
            specification: entry.resolution.spec, workspaces: workspaces, workdir: workdir, factory: factory)
    }

    /// Where the grantor's launcher reports a leased command's start and exit, under the guest's
    /// own name (the resolved spec's logical name): the trace evidence of a guest with no gate
    /// (`LeaseGuestTraceTap.ingest(observations:forGuest:)`). Nil reports nothing.
    public typealias Observe = @Sendable (_ guest: String, _ observations: [LeaseGuestObservation]) -> Void
    private let observe: Observe?

    public init(
        leasableClasses: Set<WorkspaceClass>, resolver: any WorkspaceLeaseSpecResolver,
        provider: @escaping @Sendable (WorkspaceClass) -> (any WorkspaceExecProvider)?,
        checkout: @escaping @Sendable (SessionID) async -> URL?,
        observe: Observe? = nil
    ) {
        self.leasableClasses = leasableClasses.subtracting([.host])
        self.resolver = resolver
        self.provider = provider
        self.checkout = checkout
        self.observe = observe
    }

    public func acquire(_ offer: WorkspaceLeaseOffer, adopting: WorkspaceLease?) async throws
        -> (lease: WorkspaceLease, resolution: WorkspaceLeaseResolution) {
        guard let kind = WorkspaceClass(rawValue: offer.spec.workspaceClass),
            leasableClasses.contains(kind), let provider = provider(kind)
        else { throw WorkspaceLeaseRefusalError(.servingDisabled) }
        if let worktree = offer.spec.worktree {
            guard worktree.sessionID == offer.sessionID, worktree.guestPath.hasPrefix("/"),
                worktree.guestPath != "/" else { throw WorkspaceLeaseRuntimeError.invalidWorktree }
        }
        if let prior = adopting {
            // Adoption (C5 P9): the fenced lease's guest is still warm here. The new owner's
            // lease takes the same workspace (same class and logical name, so the provider hands
            // back the guest it already runs) with the checkout mounted at the same path; the lane
            // service resets that checkout, in place, to the new owner's lane. The prior hold is
            // retired by the grantor once this returns. A prior this server does not hold, or a
            // different workspace, is an adoption that has expired.
            guard let old = entries[prior.id], old.offer.sessionID == offer.sessionID,
                old.offer.spec.logicalName == offer.spec.logicalName,
                old.resolution.spec.workspaceClass == kind
            else { throw WorkspaceLeaseRefusalError(.adoptionExpired) }
        }
        let resolution = try await resolver.resolve(offer.spec, for: offer)
        guard resolution.spec.workspaceClass == kind else {
            throw WorkspaceLeaseRefusalError(.unsupportedClass)
        }
        if offer.spec.worktree == nil {
            let local = try await provider.acquire(
                resolution.spec, for: offer.sessionID, ownerGeneration: offer.ownerGeneration, kind: .run)
            entries[local.id] = Entry(offer: offer, resolution: resolution, provider: provider, local: local)
            return (local, resolution)
        }
        if let worktree = offer.spec.worktree, let tree = await checkout(worktree.sessionID) {
            // The prepared checkout: no reset to wait for, so no deferral and no logical hold.
            let spec = try Self.mount(resolution.spec, tree: tree, guestPath: worktree.guestPath)
            let local = try await provider.acquire(
                spec, for: offer.sessionID, ownerGeneration: offer.ownerGeneration, kind: .run)
            entries[local.id] = Entry(offer: offer, resolution: resolution, provider: provider, local: local)
            return (local, WorkspaceLeaseResolution(
                spec: spec, architecture: resolution.architecture, emulated: resolution.emulated,
                guestWorktreePath: worktree.guestPath))
        }
        // The checkout is deferred (C5 P8), the capacity is not (OPT-0.7.3): a provider that has a
        // limit reserves room for this lease now, or the lease is refused here and the borrower
        // fails over at once instead of finding out at its first command.
        let reservation = provider as? any WorkspaceCapacityReserving
        if let reservation {
            guard await reservation.reserveCapacity(for: resolution.spec, leaseID: offer.leaseID) else {
                throw WorkspaceLeaseRefusalError(.capacity)
            }
            if Task.isCancelled {
                // The admission was abandoned while reserving: nothing will hold the room.
                await reservation.releaseReservation(leaseID: offer.leaseID)
                throw CancellationError()
            }
        }
        let hold = WorkspaceLease(
            id: offer.leaseID, workspace: WorkspaceID(name: offer.spec.logicalName, workspaceClass: kind),
            physicalName: offer.spec.logicalName, generation: 0, owner: offer.sessionID,
            ownerGeneration: offer.ownerGeneration, acquiredAt: Date())
        entries[hold.id] = Entry(
            offer: offer, resolution: resolution, provider: provider, reservation: reservation)
        return (hold, WorkspaceLeaseResolution(
            spec: resolution.spec, architecture: resolution.architecture, emulated: resolution.emulated,
            guestWorktreePath: offer.spec.worktree?.guestPath ?? resolution.guestWorktreePath))
    }

    public func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        guard let entry = entries[lease.id] else { throw WorkspaceExecError.unknownLease }
        let local = try await acquired(lease)
        guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        let handle = try await entry.provider.exec(exec, in: local)
        guard let observe, let guest = entry.resolution.spec.logicalName else { return handle }
        let id = UUID().uuidString
        observe(guest, [.execStarted(id: id, argv: exec.argv, cwd: exec.workdir)])
        return ObservedExecHandle(wrapping: handle) { code, durationMs in
            observe(guest, [.execExited(
                id: id, argv: exec.argv, cwd: exec.workdir, exitCode: Int(code), durationMs: durationMs)])
        }
    }

    /// The grantor's lane reported the checkout (C5 P8): acquire a deferred workspace now, so the
    /// first command finds it held. A failure is left for that command to retry and report.
    public func prepare(_ lease: WorkspaceLease) async {
        guard let entry = entries[lease.id], entry.local == nil, entry.offer.spec.worktree != nil
        else { return }
        _ = try? await acquired(lease)
    }

    /// The provider's hold for `lease`, acquiring it (once, shared by concurrent callers) when the
    /// lease's acquisition was deferred.
    private func acquired(_ lease: WorkspaceLease) async throws -> WorkspaceLease {
        guard let entry = entries[lease.id] else { throw WorkspaceExecError.unknownLease }
        if let existing = entry.local { return existing }
        let task: Task<WorkspaceLease, Error>
        if let existing = entry.acquiring { task = existing }
        else {
            let checkout = self.checkout
            task = Task {
                var spec = entry.resolution.spec
                if let worktree = entry.offer.spec.worktree {
                    guard let tree = await checkout(worktree.sessionID) else {
                        throw WorkspaceLeaseRuntimeError.checkoutUnavailable(worktree.sessionID)
                    }
                    spec = try Self.mount(spec, tree: tree, guestPath: worktree.guestPath)
                }
                // The reserved lease's own acquire presents its reservation, so the provider turns
                // that room into the hold; any other acquire counts the reservation as taken.
                if let reservation = entry.reservation {
                    return try await reservation.acquireReserved(
                        leaseID: lease.id, spec, for: lease.owner,
                        ownerGeneration: lease.ownerGeneration, kind: .run)
                }
                return try await entry.provider.acquire(
                    spec, for: lease.owner, ownerGeneration: lease.ownerGeneration, kind: .run)
            }
            entries[lease.id]?.acquiring = task
        }
        let local: WorkspaceLease
        do { local = try await task.value }
        catch {
            entries[lease.id]?.acquiring = nil
            // The deferred acquire failed (no checkout, a provider error), but the lease is still
            // granted and its first command retries: the reservation stays, or another lease could
            // take the room and the retry would be refused. It goes when the lease is released.
            throw error
        }
        guard entries[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        entries[lease.id]?.local = local
        entries[lease.id]?.acquiring = nil
        // The provider turned the reservation into its own hold: nothing is left to give back.
        entries[lease.id]?.reservation = nil
        return local
    }

    public func release(_ lease: WorkspaceLease) async {
        guard let entry = entries.removeValue(forKey: lease.id) else { return }
        if let local = entry.local { await entry.provider.release(local) }
        else if let task = entry.acquiring {
            // The deferred acquire is in flight: let it end first (the room is not free while the
            // guest comes up). A success consumed the reservation and the hold is released; a
            // failure left it, and it goes back now.
            let local = try? await task.value
            if let reservation = entry.reservation {
                await reservation.releaseReservation(leaseID: lease.id)
            }
            if let local { await entry.provider.release(local) }
        } else if let reservation = entry.reservation {
            // Released before any command acquired: the room goes back.
            await reservation.releaseReservation(leaseID: lease.id)
        }
    }

    private static func mount(_ spec: WorkspaceSpec, tree: URL, guestPath: String) throws -> WorkspaceSpec {
        switch spec {
        case .host: throw WorkspaceLeaseRuntimeError.invalidWorktree
        case .container(let s):
            return .container(ContainerSpec(
                name: s.name, image: s.image,
                mounts: s.mounts.filter { $0.container != guestPath } + [
                    .init(host: tree.path, container: guestPath, readOnly: false)],
                workdir: s.workdir, env: s.env, idleTimeout: s.idleTimeout,
                agentHomeStaging: s.agentHomeStaging, agentHomeWritable: s.agentHomeWritable,
                cpus: s.cpus, memoryGiB: s.memoryGiB, runAsUID: s.runAsUID, runAsGID: s.runAsGID,
                role: s.role, relayedSockets: s.relayedSockets, extensions: s.extensions))
        case .vm(let s):
            return .vm(VMSpec(
                name: s.name, guestOS: s.guestOS, cpus: s.cpus, memoryGiB: s.memoryGiB,
                diskGiB: s.diskGiB, mounts: s.mounts.filter { $0.guestPath != guestPath } + [
                    .init(host: tree.path, name: "lease-checkout", readOnly: false,
                          recreateHostPath: false, guestPath: guestPath)],
                workdir: s.workdir, env: s.env, idleTimeout: s.idleTimeout, guestUser: s.guestUser,
                baseImage: s.baseImage, display: s.display))
        }
    }
}

/// A leased command's handle that reports the exit the first time `wait()` returns, and otherwise
/// forwards everything: the grantor waits exactly once, and a second waiter on a handle is not
/// something every launcher's handle supports.
private final class ObservedExecHandle: ProcessHandle, ProcessStdinPacing, @unchecked Sendable {
    private let inner: any ProcessHandle
    private let started = ContinuousClock.now
    private let exited: @Sendable (_ code: Int32, _ durationMs: Int) -> Void
    private let lock = NSLock()
    private var reported = false

    init(wrapping inner: any ProcessHandle, exited: @escaping @Sendable (Int32, Int) -> Void) {
        self.inner = inner
        self.exited = exited
    }

    var stdoutLines: AsyncThrowingStream<Data, Error> { inner.stdoutLines }
    var stderrLines: AsyncThrowingStream<Data, Error> { inner.stderrLines }
    var processID: Int32 { inner.processID }
    var lastActivityNanos: UInt64 { inner.lastActivityNanos }
    var supportsHostCPUSampling: Bool { inner.supportsHostCPUSampling }
    var hasByteStreams: Bool { inner.hasByteStreams }
    var stdoutBytes: AsyncThrowingStream<Data, Error> { inner.stdoutBytes }
    var stderrBytes: AsyncThrowingStream<Data, Error> { inner.stderrBytes }
    func writeLine(_ data: Data) throws { try inner.writeLine(data) }
    func writeBytes(_ data: Data) throws { try inner.writeBytes(data) }
    /// The inner handle's stdin pacing, forwarded (lease stdin flow control, stage 1).
    var pacesStdin: Bool { (inner as? any ProcessStdinPacing)?.pacesStdin ?? false }
    func writeStdinPaced(_ data: Data) async throws {
        guard let paced = inner as? any ProcessStdinPacing else { return try inner.writeBytes(data) }
        try await paced.writeStdinPaced(data)
    }
    func closeStdin() { inner.closeStdin() }
    func sendSignal(_ sig: Int32) { inner.sendSignal(sig) }
    func forceCloseStreams() { inner.forceCloseStreams() }

    func wait() async -> Int32 {
        let code = await inner.wait()
        let first = lock.withLock {
            defer { reported = true }
            return !reported
        }
        if first {
            let elapsed = ContinuousClock.now - started
            let ms = elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            exited(code, Int(max(0, ms)))
        }
        return code
    }
}

/// A lease provider with a limited number of workspaces (OPT-0.7.3). A worktree lease whose
/// checkout is not there yet is granted as a logical hold and acquired at its first command (C5
/// P8); without a reservation a full grantor would grant it anyway and fail that command, too late
/// for the borrower to place the lease elsewhere. ``WorkspaceLeaseServer`` reserves when it grants
/// such a hold and refuses the lease (`.capacity`) when the provider has no room.
///
/// A reservation is identified by the lease id it was made for, and the reserved lease's own
/// deferred acquire presents that id (``acquireReserved(leaseID:_:for:ownerGeneration:kind:)``), so
/// the provider turns that very room into the hold. The provider's ordinary
/// `WorkspaceLeasing.acquire` is any other acquire: it counts every outstanding reservation as
/// taken. A reservation ends exactly once: consumed by a successful ``acquireReserved``, or given
/// back by ``releaseReservation(leaseID:)`` (the lease was released first). A failed
/// ``acquireReserved`` leaves it, because the lease is still granted and its first command retries.
///
/// SPI, not API (owner, 2026-12-11: "VM provider only, via SPI"): the app's macOS VM provider
/// adopts it from another package with `@_spi(HostSafety) import HydrangeaWorkspaceRuntime` and
/// `@_spi(HostSafety) extension Provider: WorkspaceCapacityReserving`. The group is `HostSafety`
/// ("shared with the embedding host, no compatibility promise"); the protocol and each requirement
/// have an approved key in `SPI-APPROVED.txt`. A provider with no limit (the container provider)
/// does not adopt it and is never refused here.
@_spi(HostSafety) public protocol WorkspaceCapacityReserving: Sendable {
    /// Reserve room for one workspace of `spec` for the lease `leaseID`; false when there is none.
    /// While the reservation stands, every acquire other than the lease's own counts the room as
    /// taken.
    func reserveCapacity(for spec: WorkspaceSpec, leaseID: UUID) async -> Bool
    /// The acquire of the reserved lease `leaseID`: the provider's ordinary acquire, admitted on
    /// that lease's reservation. On success the reservation becomes the returned hold (the provider
    /// counts the hold from then on, with no moment in which both count, or neither). On failure
    /// the reservation stays, so a retry finds its room. When `leaseID` holds no reservation (it was
    /// released meanwhile) this is an ordinary acquire.
    func acquireReserved(
        leaseID: UUID, _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease
    /// Give back `leaseID`'s reservation. Idempotent, and a no-op once ``acquireReserved`` consumed
    /// it or for an id that never reserved.
    func releaseReservation(leaseID: UUID) async
}

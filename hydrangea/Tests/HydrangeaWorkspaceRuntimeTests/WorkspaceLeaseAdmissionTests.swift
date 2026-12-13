import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
@_spi(HostSafety) import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

// OPT-0.7.3: a worktree lease whose checkout is not there yet is granted as a logical hold (C5 P8)
// only after its provider reserved room for it; a full provider refuses the lease at once
// (`.capacity`), so the borrower fails over; and every reservation is given back exactly once on
// every path. `WorkspaceCapacityReserving` is `@_spi(HostSafety)` (owner, 2026-12-11: VM provider only, via SPI): the
// app's macOS VM provider adopts it from another package; these tests adopt it with a stand-in provider.
// Round 4 (fix4): the reserved lease's own acquire presents its reservation (F1), and a FAILED
// deferred acquire keeps it, since the lease is still granted and its first command retries (F2).

private let session = SessionID(rawValue: "opt-0-7-3")
private let guest = VMSpec(name: "leased", guestOS: .linux, cpus: 2, memoryGiB: 2,
                           workdir: "/owner/work", idleTimeout: 60, guestUser: "agent")

/// A provider with `capacity` workspaces that counts every reservation call.
private actor ReservingProvider: WorkspaceExecProvider, WorkspaceCapacityReserving {
    let capacity: Int
    var failAcquire = false
    /// When set, `reserveCapacity` waits for `openGate()` before answering.
    var gated = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var reserved: Set<UUID> = []
    private(set) var reserveCalls: [UUID] = []
    private(set) var releaseCalls: [UUID] = []
    /// The reservations a successful `acquireReserved` turned into a hold.
    private(set) var consumed: [UUID] = []
    private(set) var holds: [UUID] = []
    private(set) var acquireCalls = 0
    private(set) var reservedAcquireCalls: [UUID] = []

    init(capacity: Int) { self.capacity = capacity }

    func setFailAcquire(_ value: Bool) { failAcquire = value }
    func setGated(_ value: Bool) { gated = value }
    func openGate() {
        gated = false
        for waiter in gateWaiters { waiter.resume() }
        gateWaiters = []
    }
    var waitingAtGate: Int { gateWaiters.count }

    func reserveCapacity(for spec: WorkspaceSpec, leaseID: UUID) async -> Bool {
        reserveCalls.append(leaseID)
        if gated { await withCheckedContinuation { gateWaiters.append($0) } }
        guard reserved.count + holds.count < capacity else { return false }
        reserved.insert(leaseID)
        return true
    }

    func releaseReservation(leaseID: UUID) async {
        releaseCalls.append(leaseID)
        reserved.remove(leaseID)
    }

    /// An acquire that presents no reservation: every outstanding reservation counts as taken.
    func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
                 kind: WorkspaceLease.Kind) async throws -> WorkspaceLease {
        acquireCalls += 1
        if failAcquire { throw WorkspaceLeaseRefusalError(.workspaceFailed, detail: "boom") }
        guard holds.count + reserved.count < capacity else {
            throw WorkspaceLeaseRefusalError(.capacity)
        }
        return makeHold(spec, owner, ownerGeneration)
    }

    /// The reserved lease's own acquire: its reservation becomes the hold; a failure keeps it.
    func acquireReserved(leaseID: UUID, _ spec: WorkspaceSpec, for owner: SessionID,
                         ownerGeneration: UInt64?, kind: WorkspaceLease.Kind) async throws -> WorkspaceLease {
        acquireCalls += 1
        reservedAcquireCalls.append(leaseID)
        if failAcquire { throw WorkspaceLeaseRefusalError(.workspaceFailed, detail: "boom") }
        if reserved.remove(leaseID) != nil {
            consumed.append(leaseID)
        } else {
            // Released meanwhile: an ordinary acquire.
            guard holds.count + reserved.count < capacity else { throw WorkspaceLeaseRefusalError(.capacity) }
        }
        return makeHold(spec, owner, ownerGeneration)
    }

    private func makeHold(_ spec: WorkspaceSpec, _ owner: SessionID, _ ownerGeneration: UInt64?) -> WorkspaceLease {
        let lease = WorkspaceLease(
            workspace: .init(name: "guest", workspaceClass: spec.workspaceClass),
            physicalName: "physical", generation: 1, owner: owner,
            ownerGeneration: ownerGeneration, acquiredAt: Date())
        holds.append(lease.id)
        return lease
    }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        FakeProcessHandle()
    }
    func release(_ lease: WorkspaceLease) async { holds.removeAll { $0 == lease.id } }
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment? { nil }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }

    /// Every lease whose reservation was given back more than once (must be none).
    var releasedTwice: [UUID] {
        Dictionary(grouping: releaseCalls, by: { $0 }).filter { $0.value.count > 1 }.map(\.key)
    }
}

private struct Resolver: WorkspaceLeaseSpecResolver {
    func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution { .init(spec: .vm(guest), architecture: "arm64") }
}

/// The session's checkout, absent until `ready`.
private final class Checkout: @unchecked Sendable {
    private let lock = NSLock()
    private var tree: URL?
    func ready(_ url: URL) { lock.withLock { tree = url } }
    var current: URL? { lock.withLock { tree } }
}

@Suite("Workspace leases: capacity is reserved when a deferred hold is granted (OPT-0.7.3)")
struct WorkspaceLeaseAdmissionTests {
    private func offer(_ id: UUID = UUID()) -> WorkspaceLeaseOffer {
        .init(leaseID: id, sessionID: session, ownerGeneration: 4,
              spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "leased",
                          worktree: .init(sessionID: session, projectUUID: UUID(), guestPath: "/owner/work")))
    }

    private func server(_ provider: ReservingProvider, _ checkout: Checkout) -> WorkspaceLeaseServer {
        WorkspaceLeaseServer(leasableClasses: [.linuxVM], resolver: Resolver(),
            provider: { _ in provider }, checkout: { _ in checkout.current })
    }

    @Test("A full grantor refuses a deferred worktree lease at acquire, with .capacity")
    func aFullGrantorRefusesAtAcquire() async throws {
        let provider = ReservingProvider(capacity: 0)
        let server = server(provider, Checkout())
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await server.acquire(offer(), adopting: nil)
        }
        #expect(await provider.reserveCalls.count == 1)
        #expect(await provider.acquireCalls == 0)
    }

    @Test("One room: the second lease is refused while the first holds it, and admitted once it is released")
    func oneRoomIsHeldByTheFirstLease() async throws {
        let provider = ReservingProvider(capacity: 1)
        let server = server(provider, Checkout())
        let (first, _) = try await server.acquire(offer(), adopting: nil)
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await server.acquire(offer(), adopting: nil)
        }
        await server.release(first)
        let (third, _) = try await server.acquire(offer(), adopting: nil)
        await server.release(third)
        #expect(await provider.reserved.isEmpty)
        #expect(await provider.releasedTwice.isEmpty)
    }

    @Test("Every reservation is given back exactly once: release, acquired, failed acquire, provider error, cancellation")
    func everyReservationIsReleasedOnce() async throws {
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent("opt-0-7-3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        let provider = ReservingProvider(capacity: 4)
        let checkout = Checkout()
        let server = server(provider, checkout)
        var granted = 0

        // 1. Released before any command.
        let (released, _) = try await server.acquire(offer(), adopting: nil)
        granted += 1
        await server.release(released)
        #expect(await provider.reserved.isEmpty)

        // 2. The checkout never comes: the first command fails, but the lease is still granted and
        // would retry, so its reservation STAYS (fix4 F2: it used to go) until the lease is released.
        let (noCheckout, _) = try await server.acquire(offer(), adopting: nil)
        granted += 1
        await #expect(throws: WorkspaceLeaseRuntimeError.checkoutUnavailable(session)) {
            _ = try await server.exec(.init(argv: ["true"], workdir: "/owner/work"), in: noCheckout)
        }
        #expect(await provider.reserved == [noCheckout.id])
        await server.release(noCheckout)
        #expect(await provider.reserved.isEmpty)

        // 3. The provider fails the deferred acquire (the checkout comes after the grant): the
        // reservation stays, as in 2.
        await provider.setFailAcquire(true)
        let (failing, _) = try await server.acquire(offer(), adopting: nil)
        granted += 1
        #expect(await provider.reserved.count == 1)
        checkout.ready(tree)
        await server.prepare(failing)
        #expect(await provider.acquireCalls == 1)
        #expect(await provider.reserved == [failing.id])  // kept for the retry (F2)
        await provider.setFailAcquire(false)
        await server.release(failing)
        #expect(await provider.reserved.isEmpty)

        // 4. Acquired (on a server whose checkout comes after the grant): the provider's hold
        // counts from then on, the reservation goes; release frees the hold.
        let deferredChecks = Checkout()
        let deferredServer = self.server(provider, deferredChecks)
        let (deferred, _) = try await deferredServer.acquire(offer(), adopting: nil)
        granted += 1
        #expect(await provider.reserved.count == 1)
        deferredChecks.ready(tree)
        await deferredServer.prepare(deferred)
        #expect(await provider.reserved.isEmpty)
        #expect(await provider.holds.count == 1)
        await deferredServer.release(deferred)
        #expect(await provider.holds.isEmpty)

        // 5. Cancelled while the provider is reserving.
        await provider.setGated(true)
        let noTreeServer = self.server(provider, Checkout())
        let cancelled = Task { try await noTreeServer.acquire(offer(), adopting: nil) }
        #expect(await eventually { await provider.waitingAtGate == 1 })
        cancelled.cancel()
        await provider.openGate()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(await provider.reserved.isEmpty)

        // The count: one release per reservation, none twice.
        // (A reservation ends by being given back or by becoming the hold of its own acquire.)
        let reserves = await provider.reserveCalls
        let ends = await provider.releaseCalls + provider.consumed
        #expect(Set(reserves) == Set(ends))
        #expect(reserves.count == ends.count)
        #expect(await provider.releasedTwice.isEmpty)
        #expect(granted == 4)
    }

    @Test("A FAILED deferred acquire keeps the reservation: nobody else takes the room, and the retry gets it")
    func aFailedAcquireKeepsTheRoomForTheRetry() async throws {
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent("opt-0-7-3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        let provider = ReservingProvider(capacity: 1)
        let checkout = Checkout()
        let server = server(provider, checkout)
        let (first, _) = try await server.acquire(offer(), adopting: nil)
        // The lane reports the checkout; the provider fails (an image pull, a VM boot): the lease
        // stays granted.
        await provider.setFailAcquire(true)
        checkout.ready(tree)
        await server.prepare(first)
        #expect(await provider.reserved == [first.id])
        // Another offer finds no room (before the fix it was granted, and the retry then failed).
        await provider.setFailAcquire(false)
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await server.acquire(offer(), adopting: nil)
        }
        // The first lease's first command retries and succeeds, on its own reservation.
        _ = try await server.exec(.init(argv: ["true"], workdir: "/owner/work"), in: first)
        #expect(await provider.reserved.isEmpty)
        #expect(await provider.holds.count == 1)
        #expect(await provider.consumed == [first.id])
        await server.release(first)
        #expect(await provider.holds.isEmpty)
        #expect(await provider.releasedTwice.isEmpty)
    }

    @Test("An acquire that presents no reservation cannot take a reserved room; the reserved lease's own acquire can")
    func anUnreservedAcquireCannotTakeAReservedRoom() async throws {
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent("opt-0-7-3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        let provider = ReservingProvider(capacity: 1)
        let checkout = Checkout()
        let server = server(provider, checkout)
        // A deferred worktree lease reserves the one room.
        let (reservedLease, _) = try await server.acquire(offer(), adopting: nil)
        #expect(await provider.reserved == [reservedLease.id])
        // An offer with no worktree acquires at once, with no reservation: refused, the room is A's.
        let plain = WorkspaceLeaseOffer(
            leaseID: UUID(), sessionID: session, ownerGeneration: 4,
            spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: "plain"))
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await server.acquire(plain, adopting: nil)
        }
        // A prepared checkout (the other unreserved path) is refused the same way.
        checkout.ready(tree)
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await server.acquire(offer(), adopting: nil)
        }
        // The reserved lease's first command succeeds: its acquire presented the reservation.
        _ = try await server.exec(.init(argv: ["true"], workdir: "/owner/work"), in: reservedLease)
        #expect(await provider.reservedAcquireCalls == [reservedLease.id])
        #expect(await provider.consumed == [reservedLease.id])
        #expect(await provider.holds.count == 1)
        #expect(await provider.reserved.isEmpty)
        await server.release(reservedLease)
        #expect(await provider.holds.isEmpty)
        #expect(await provider.releasedTwice.isEmpty)
    }

    @Test("A release while the deferred acquire is in flight gives the reservation back once, and the hold too")
    func releaseDuringTheDeferredAcquire() async throws {
        let tree = FileManager.default.temporaryDirectory.appendingPathComponent("opt-0-7-3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        let provider = ReservingProvider(capacity: 2)
        let checkout = Checkout()
        let server = server(provider, checkout)
        let (lease, _) = try await server.acquire(offer(), adopting: nil)
        checkout.ready(tree)
        async let prepared: Void = server.prepare(lease)
        await server.release(lease)
        await prepared
        #expect(await eventually { await provider.holds.isEmpty })
        #expect(await provider.reserved.isEmpty)
        #expect(await provider.releasedTwice.isEmpty)
    }

    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}

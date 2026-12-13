#if os(macOS)
import Foundation
import HydrangeaProtocol
@_spi(HostSafety) import HydrangeaWorkspaceRuntime
import Testing

@testable import NucleicCore

// OPT-0.7.3 on the app side: the macOS VM lease provider reserves room for a deferred worktree lease,
// so a Mac at its VM ceiling refuses the lease up front (`.capacity`) instead of failing its first
// command. No VM is ever started: the provider's admission and start go through `MacVMGuestSlots`,
// here a stand-in that follows the engine's admission (`MacVMAdmission`, the same rule) and its order
// of events (admitted, then registered in the registry, then ready; a failed boot rolls back).
// The manager under the provider is a real, idle one on a scratch store; nothing here reaches it.

/// The engine's admission and boot, without a guest.
private actor FakeSlots: MacVMGuestSlots {
    let totalLimit: Int
    let macOSLimit: Int
    /// In the registry (and holding a slot).
    private var live: [String: WorkspaceGuestOS] = [:]
    /// Admitted by the engine (a boot in flight), maybe not in the registry yet.
    private var booting: [String: WorkspaceGuestOS] = [:]
    private var diskSuspended: [String: WorkspaceGuestOS] = [:]
    private(set) var startCalls: [String] = []
    private(set) var finishedCalls: [String] = []
    private var failures = 0
    private var parkStarts = false
    private var registerWhileParked = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    init(total: Int, macOS: Int? = nil) {
        totalLimit = total
        macOSLimit = macOS ?? total
    }

    var parkedStarts: Int { parked.count }
    func failNextStarts(_ count: Int) { failures = count }
    /// Hold every start after the engine admitted it. `registered`: the guest is already in the
    /// registry (the boot is past its clone), otherwise it is only counted as a boot in flight.
    func parkStarts(registered: Bool) { parkStarts = true; registerWhileParked = registered }
    func openStarts() {
        parkStarts = false
        let waiting = parked
        parked = []
        for waiter in waiting { waiter.resume() }
    }
    func setLive(_ name: String, _ os: WorkspaceGuestOS) { live[name] = os }
    func stop(_ name: String) { live[name] = nil }
    func suspendToDisk(_ name: String) {
        if let os = live.removeValue(forKey: name) { diskSuspended[name] = os }
    }
    var liveNames: Set<String> { Set(live.keys) }

    func admission() -> MacVMAdmission {
        var occupied: [WorkspaceGuestOS: Int] = [:]
        for name in Set(live.keys).union(booting.keys) {
            guard let os = live[name] ?? booting[name] else { continue }
            occupied[os, default: 0] += 1
        }
        return MacVMAdmission(totalLimit: totalLimit, macOSLimit: macOSLimit, occupied: occupied)
    }

    func runningVMs() -> [MacVMEntry] {
        live.map { MacVMEntry(name: $0.key, ipAddress: nil, os: $0.value) }
            + diskSuspended.map {
                MacVMEntry(name: $0.key, ipAddress: nil, os: $0.value, paused: true, suspendedToDisk: true)
            }
    }

    func finished(name: String) { finishedCalls.append(name) }

    func ensureRunning(_ spec: MacVMSpec) async throws -> (name: String, ipAddress: String) {
        startCalls.append(spec.name)
        if live[spec.name] != nil { return (spec.name, "10.0.0.2") }
        diskSuspended[spec.name] = nil
        let admitted = admission()
        guard admitted.hasSlot(for: spec.os) else {
            throw MacVMError.concurrencyLimit(admitted.bindingLimit(for: spec.os))
        }
        booting[spec.name] = spec.os
        defer { booting[spec.name] = nil }
        if parkStarts {
            if registerWhileParked { live[spec.name] = spec.os }
            await withCheckedContinuation { parked.append($0) }
        }
        if failures > 0 {
            failures -= 1
            live[spec.name] = nil
            throw MacVMError.startFailed("boom")
        }
        live[spec.name] = spec.os
        return (spec.name, "10.0.0.2")
    }
}

private func vm(_ name: String, _ os: WorkspaceGuestOS = .linux) -> WorkspaceSpec {
    .vm(VMSpec(name: name, guestOS: os, cpus: 2, memoryGiB: 2, idleTimeout: 60, guestUser: "agent"))
}

private let session = SessionID(rawValue: "opt-0-7-3-vm")

/// The provider over a stand-in, on a manager that is never asked to start anything.
private struct Rig {
    let provider: MacVMWorkspaceExecProvider
    let slots: FakeSlots
    let root: URL

    init(total: Int, macOS: Int? = nil) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("macvm-capacity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        slots = FakeSlots(total: total, macOS: macOS)
        provider = MacVMWorkspaceExecProvider(
            manager: MacVMManager(engine: MacVMEngine(storageRoot: root)), slots: slots)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    /// An ordinary acquire (no reservation presented).
    func acquire(_ name: String) async throws -> WorkspaceLease {
        try await provider.acquire(vm(name), for: session, ownerGeneration: 1, kind: .run)
    }

    func acquireReserved(_ id: UUID, _ name: String) async throws -> WorkspaceLease {
        try await provider.acquireReserved(
            leaseID: id, vm(name), for: session, ownerGeneration: 1, kind: .run)
    }
}

/// The ceiling a refused acquire reports, or nil when it did not fail that way.
private func ceiling(of error: any Error) -> Int? {
    if case MacVMError.concurrencyLimit(let limit) = error { return limit }
    return nil
}

private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@Suite("macOS VM provider: capacity reservation (OPT-0.7.3)")
struct MacVMCapacityReservationTests {
    @Test("A full provider refuses a reservation; one with room accepts it once per lease")
    func aFullProviderRefusesAReservation() async throws {
        let rig = try Rig(total: 1)
        defer { rig.cleanUp() }
        await rig.slots.setLive("running", .linux)
        #expect(await rig.provider.reserveCapacity(for: vm("other"), leaseID: UUID()) == false)
        #expect(await rig.provider.reservationCount == 0)

        let roomy = try Rig(total: 2)
        defer { roomy.cleanUp() }
        await roomy.slots.setLive("running", .linux)
        let lease = UUID()
        #expect(await roomy.provider.reserveCapacity(for: vm("other"), leaseID: lease))
        #expect(await roomy.provider.reserveCapacity(for: vm("other"), leaseID: lease))  // same lease: still one
        #expect(await roomy.provider.reservationCount == 1)
        // The ceiling is the engine's own: nothing was started to find out.
        #expect(await roomy.slots.startCalls.isEmpty)
        // A spec that is not a VM has no room here.
        #expect(await roomy.provider.reserveCapacity(for: .host, leaseID: UUID()) == false)
    }

    @Test("The macOS ceiling and the total ceiling are the engine's: a macOS guest needs both, a Linux guest only the total")
    func bothCeilingsApply() async throws {
        let rig = try Rig(total: 3, macOS: 1)
        defer { rig.cleanUp() }
        #expect(await rig.provider.reserveCapacity(for: vm("mac-1", .macOS), leaseID: UUID()))
        #expect(await rig.provider.reserveCapacity(for: vm("mac-2", .macOS), leaseID: UUID()) == false)
        #expect(await rig.provider.reserveCapacity(for: vm("lin-1"), leaseID: UUID()))
        #expect(await rig.provider.reserveCapacity(for: vm("lin-2"), leaseID: UUID()))
        #expect(await rig.provider.reserveCapacity(for: vm("lin-3"), leaseID: UUID()) == false)  // three promised
    }

    @Test("A guest suspended to disk holds no slot, so its lease needs room like any other")
    func aDiskSuspendedGuestNeedsRoom() async throws {
        let rig = try Rig(total: 1)
        defer { rig.cleanUp() }
        await rig.slots.setLive("other", .linux)
        await rig.slots.setLive("saved", .linux)
        await rig.slots.suspendToDisk("saved")
        #expect(await rig.provider.reserveCapacity(for: vm("saved"), leaseID: UUID()) == false)
        await rig.slots.stop("other")
        #expect(await rig.provider.reserveCapacity(for: vm("saved"), leaseID: UUID()))
    }

    @Test("A reservation holds its room against an ordinary acquire, which is refused with the engine's own error and starts nothing")
    func aReservationHoldsTheRoomAgainstAnOrdinaryAcquire() async throws {
        let rig = try Rig(total: 1)
        defer { rig.cleanUp() }
        #expect(await rig.provider.reserveCapacity(for: vm("a"), leaseID: UUID()))
        do {
            _ = try await rig.acquire("b")
            Issue.record("an ordinary acquire took a reserved room")
        } catch { #expect(ceiling(of: error) == 1, "refused as \(error)") }
        #expect(await rig.slots.startCalls.isEmpty)
        // A second reservation finds no room either.
        #expect(await rig.provider.reserveCapacity(for: vm("b"), leaseID: UUID()) == false)
        // Without a reservation outstanding an acquire goes straight to the engine, as it always did.
        let free = try Rig(total: 1)
        defer { free.cleanUp() }
        _ = try await free.acquire("b")
        #expect(await free.slots.startCalls == ["b"])
        #expect(await free.provider.holdCount("b") == 1)
    }

    @Test("The reserved acquire succeeds on its reservation, and the room is counted once afterwards: by the hold, not also by the reservation")
    func theReservedAcquireSucceedsAndTheCountStaysRight() async throws {
        let rig = try Rig(total: 2)
        defer { rig.cleanUp() }
        let first = UUID(), second = UUID()
        #expect(await rig.provider.reserveCapacity(for: vm("a"), leaseID: first))
        #expect(await rig.provider.reserveCapacity(for: vm("b"), leaseID: second))
        #expect(await rig.provider.reserveCapacity(for: vm("c"), leaseID: UUID()) == false)  // two promised

        let lease = try await rig.acquireReserved(first, "a")
        #expect(lease.physicalName == "a")
        #expect(await rig.provider.reservationCount == 1)  // `second` only: `first` became the hold
        #expect(await rig.provider.startsInFlight == 0)
        #expect(await rig.provider.holdCount("a") == 1)
        #expect(await rig.slots.liveNames == ["a"])
        // Room is still two taken (the hold of a, the reservation of b), not three and not one:
        #expect(await rig.provider.reserveCapacity(for: vm("c"), leaseID: UUID()) == false)
        // ... and once a's guest is gone and b's reservation given back, exactly two are free again.
        await rig.provider.release(lease)
        await rig.slots.stop("a")
        await rig.provider.releaseReservation(leaseID: second)
        #expect(await rig.provider.reserveCapacity(for: vm("c"), leaseID: UUID()))
        #expect(await rig.provider.reserveCapacity(for: vm("d"), leaseID: UUID()))
        #expect(await rig.provider.reserveCapacity(for: vm("e"), leaseID: UUID()) == false)
        #expect(await rig.slots.finishedCalls == ["a"])
    }

    @Test("A failed start keeps the reservation: nobody else takes the room and the retry succeeds on it")
    func aFailedStartKeepsTheReservation() async throws {
        let rig = try Rig(total: 1)
        defer { rig.cleanUp() }
        let id = UUID()
        #expect(await rig.provider.reserveCapacity(for: vm("a"), leaseID: id))
        await rig.slots.failNextStarts(1)
        do {
            _ = try await rig.acquireReserved(id, "a")
            Issue.record("the start was meant to fail")
        } catch { #expect(ceiling(of: error) == nil) }
        #expect(await rig.provider.reservationCount == 1)
        #expect(await rig.provider.startsInFlight == 0)
        #expect(await rig.provider.holdCount("a") == 0)
        // The room is still the lease's: another lease finds none, and an ordinary acquire is refused.
        #expect(await rig.provider.reserveCapacity(for: vm("b"), leaseID: UUID()) == false)
        do {
            _ = try await rig.acquire("b")
            Issue.record("an ordinary acquire took the room of a failed start")
        } catch { #expect(ceiling(of: error) == 1) }
        // The retry succeeds on the same reservation.
        let lease = try await rig.acquireReserved(id, "a")
        #expect(lease.physicalName == "a")
        #expect(await rig.provider.reservationCount == 0)
        #expect(await rig.provider.holdCount("a") == 1)
    }

    @Test("A reservation made while the first lease's guest is registered and booting is not counted twice")
    func aSecondReservationWhileTheFirstGuestBoots() async throws {
        let rig = try Rig(total: 2)
        defer { rig.cleanUp() }
        let first = UUID()
        #expect(await rig.provider.reserveCapacity(for: vm("a"), leaseID: first))
        await rig.slots.parkStarts(registered: true)
        let start = Task { try await rig.acquireReserved(first, "a") }
        #expect(await eventually { await rig.slots.parkedStarts == 1 })
        // a is in the engine's registry now: the engine counts it, the reservation does not.
        #expect(await rig.provider.reserveCapacity(for: vm("b"), leaseID: UUID()))
        #expect(await rig.provider.reserveCapacity(for: vm("c"), leaseID: UUID()) == false)
        await rig.slots.openStarts()
        _ = try await start.value
        #expect(await rig.provider.reservationCount == 1)  // b's
        #expect(await rig.provider.startsInFlight == 0)
    }

    @Test("KNOWN LIMIT: before the booting guest is in the registry it is counted by the engine and by its claim; the error is toward refusing")
    func theWindowBeforeTheGuestIsRegisteredOverCounts() async throws {
        let rig = try Rig(total: 2)
        defer { rig.cleanUp() }
        let first = UUID()
        #expect(await rig.provider.reserveCapacity(for: vm("a"), leaseID: first))
        await rig.slots.parkStarts(registered: false)
        let start = Task { try await rig.acquireReserved(first, "a") }
        #expect(await eventually { await rig.slots.parkedStarts == 1 })
        // One slot is really free, but a is counted twice until it is registered. Never the other way:
        // if the answer is ever true here the check is exact, and this expectation should flip.
        #expect(await rig.provider.reserveCapacity(for: vm("b"), leaseID: UUID()) == false)
        await rig.slots.openStarts()
        _ = try await start.value
        // The start is over: the room is exactly the hold's, and one slot is free for real.
        #expect(await rig.provider.reserveCapacity(for: vm("b"), leaseID: UUID()))
        #expect(await rig.provider.reserveCapacity(for: vm("c"), leaseID: UUID()) == false)
    }

    @Test("A reservation released while its guest starts leaves the start counted, and the success is an ordinary hold released once")
    func aReservationReleasedDuringItsStart() async throws {
        let rig = try Rig(total: 1)
        defer { rig.cleanUp() }
        let id = UUID()
        #expect(await rig.provider.reserveCapacity(for: vm("a"), leaseID: id))
        await rig.slots.parkStarts(registered: false)
        let start = Task { try await rig.acquireReserved(id, "a") }
        #expect(await eventually { await rig.slots.parkedStarts == 1 })
        await rig.provider.releaseReservation(leaseID: id)
        await rig.provider.releaseReservation(leaseID: id)  // idempotent
        #expect(await rig.provider.reservationCount == 0)
        #expect(await rig.provider.startsInFlight == 1)
        // The guest that is starting still takes its room.
        #expect(await rig.provider.reserveCapacity(for: vm("b"), leaseID: UUID()) == false)
        await rig.slots.openStarts()
        let lease = try await start.value
        #expect(await rig.provider.reservationCount == 0)
        #expect(await rig.provider.startsInFlight == 0)
        #expect(await rig.provider.holdCount("a") == 1)
        await rig.provider.release(lease)
        await rig.provider.release(lease)
        #expect(await rig.slots.finishedCalls == ["a"])
    }

    @Test("A reserved acquire with no reservation (released, or made for another guest) is an ordinary acquire")
    func anAcquireWithoutItsReservationIsOrdinary() async throws {
        let rig = try Rig(total: 1)
        defer { rig.cleanUp() }
        // Nothing reserved, room free: it just starts.
        let lease = try await rig.acquireReserved(UUID(), "a")
        #expect(await rig.provider.holdCount("a") == 1)
        // Another lease's reservation of a different guest holds the room: the reserved-looking
        // acquire of a stranger is refused like any ordinary one.
        let full = try Rig(total: 1)
        defer { full.cleanUp() }
        let mine = UUID()
        #expect(await full.provider.reserveCapacity(for: vm("a"), leaseID: mine))
        do {
            _ = try await full.acquireReserved(mine, "other")  // reservation is for "a"
            Issue.record("a reservation for one guest started another")
        } catch { #expect(ceiling(of: error) == 1) }
        #expect(await full.provider.reservationCount == 1)
        await rig.provider.release(lease)
    }

    @Test("Adoption at capacity one: the new lease of the same guest is not refused by its prior's hold or reservation")
    func adoptionAtCapacityOne() async throws {
        // The prior lease holds the one guest.
        let held = try Rig(total: 1)
        defer { held.cleanUp() }
        let prior = try await held.acquire("leased")
        #expect(await held.provider.reserveCapacity(for: vm("leased"), leaseID: UUID()))
        #expect(await held.provider.reserveCapacity(for: vm("another"), leaseID: UUID()) == false)
        // With another lease's reservation outstanding, the same-guest acquire (a renewal) still goes.
        let roomy = try Rig(total: 2)
        defer { roomy.cleanUp() }
        _ = try await roomy.acquire("leased")
        #expect(await roomy.provider.reserveCapacity(for: vm("elsewhere"), leaseID: UUID()))
        _ = try await roomy.acquire("leased")
        do {
            _ = try await roomy.acquire("third")
            Issue.record("an ordinary acquire took a room reserved for another lease")
        } catch { #expect(ceiling(of: error) == 2) }
        await held.provider.release(prior)
    }

    @Test("Through the lease server: an adoption at capacity one is granted while the prior's reservation still stands, and the room ends up the new lease's")
    func adoptionThroughTheServer() async throws {
        let rig = try Rig(total: 1)
        defer { rig.cleanUp() }
        let checkout = Checkout()
        let server = WorkspaceLeaseServer(
            leasableClasses: [.linuxVM], resolver: NameResolver(),
            provider: { _ in rig.provider }, checkout: { _ in checkout.current })
        let (prior, _) = try await server.acquire(offer("leased"), adopting: nil)
        #expect(await rig.provider.reservationCount == 1)
        // Another guest finds no room.
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await server.acquire(offer("elsewhere"), adopting: nil)
        }
        // The adoption: same session, same logical name. The server reserves for the new lease
        // while the prior's reservation still counts, and only then does the grantor retire the prior.
        let (adopted, _) = try await server.acquire(offer("leased"), adopting: prior)
        #expect(await rig.provider.reservationCount == 2)
        await server.release(prior)
        #expect(await rig.provider.reservationCount == 1)
        await #expect(throws: WorkspaceLeaseRefusalError(.capacity)) {
            _ = try await server.acquire(offer("elsewhere"), adopting: nil)
        }
        // The checkout comes: the new lease's guest starts on its own reservation.
        let tree = FileManager.default.temporaryDirectory
            .appendingPathComponent("macvm-capacity-tree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tree) }
        checkout.ready(tree)
        await server.prepare(adopted)
        #expect(await rig.provider.reservationCount == 0)
        #expect(await rig.provider.holdCount("leased") == 1)
        #expect(await rig.slots.startCalls == ["leased"])
        await server.release(adopted)
        #expect(await rig.slots.finishedCalls == ["leased"])
    }

    @Test("Every reservation ends exactly once: consumed by its own start, or given back, never both and never twice")
    func everyReservationEndsOnce() async throws {
        let rig = try Rig(total: 6)
        defer { rig.cleanUp() }
        let ids = (0..<5).map { _ in UUID() }
        var accepted = 0
        for (index, id) in ids.enumerated() {
            if await rig.provider.reserveCapacity(for: vm("g\(index)"), leaseID: id) { accepted += 1 }
        }
        #expect(accepted == 5)
        var ended = 0
        var before = accepted
        func settle(_ expected: Int) async {
            let now = await rig.provider.reservationCount
            ended += before - now
            before = now
            #expect(now == expected)
        }
        // 0: consumed by its start.
        _ = try await rig.acquireReserved(ids[0], "g0")
        await settle(4)
        // 1: its start fails, then it is given back.
        await rig.slots.failNextStarts(1)
        _ = try? await rig.acquireReserved(ids[1], "g1")
        await settle(4)
        await rig.provider.releaseReservation(leaseID: ids[1])
        await settle(3)
        // 2: given back before any start.
        await rig.provider.releaseReservation(leaseID: ids[2])
        await settle(2)
        // 3: consumed by a start that succeeds on a retry.
        _ = try await rig.acquireReserved(ids[3], "g3")
        await settle(1)
        // A second release, of an id that was consumed or already given back, ends nothing.
        for id in [ids[0], ids[1], ids[2], ids[3], UUID()] { await rig.provider.releaseReservation(leaseID: id) }
        await settle(1)
        // 4: given back.
        await rig.provider.releaseReservation(leaseID: ids[4])
        await settle(0)
        #expect(ended == accepted)
        #expect(await rig.provider.startsInFlight == 0)
        #expect(await rig.provider.holdCount("g0") == 1)
        #expect(await rig.provider.holdCount("g3") == 1)
    }

    // MARK: Lease server fixtures

    private func offer(_ name: String) -> WorkspaceLeaseOffer {
        .init(leaseID: UUID(), sessionID: session, ownerGeneration: 4,
              spec: .init(workspaceClass: "linuxVM", architectures: ["arm64"], logicalName: name,
                          worktree: .init(sessionID: session, projectUUID: UUID(), guestPath: "/owner/work")))
    }
}

/// Resolves every offer to a Linux VM named by the offer's logical name.
private struct NameResolver: WorkspaceLeaseSpecResolver {
    func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
        -> WorkspaceLeaseResolution {
        .init(spec: vm(spec.logicalName), architecture: "arm64")
    }
}

/// The session's checkout, absent until `ready`.
private final class Checkout: @unchecked Sendable {
    private let lock = NSLock()
    private var tree: URL?
    func ready(_ url: URL) { lock.withLock { tree = url } }
    var current: URL? { lock.withLock { tree } }
}
#endif

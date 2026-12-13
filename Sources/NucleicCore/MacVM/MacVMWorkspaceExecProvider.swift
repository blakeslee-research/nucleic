// The `.vm` placement served through the VM manager (C1 D6, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §5.1): the exec adapter's VM provider in the app, in place of the SDK's `VMEngineExecProvider`
// over the bare engine, which applies none of the manager's policy. The portable `VMWorkspaceManager`
// (D4's move) replaces this with a native conformance.
//
// Compiled only where MacVMManager.swift is (Package.swift excludes it on Linux and Windows).
#if os(macOS)
import Foundation
import HydrangeaProtocol
@_spi(HostSafety) import HydrangeaWorkspaceRuntime

/// The app's VM manager as the exec adapter's VM provider (C1 D6). A lease is the manager's
/// ``MacVMManager/ensureRunning(_:)``, so the concurrent-guest admission (and the store's eviction
/// ranking once bound), the transparent resume of a suspended guest and the busy count all apply;
/// its release is ``MacVMManager/finished(name:)``, once per lease, which re-arms the idle timer (the
/// idle stop, and the Done suspend and reap the store drives, see their turn as over). Execs go
/// through the manager's typed exec, so an attributed one gets Managed Git and an empty workdir is
/// the guest account's home. A run attached to a lease hears when its guest stops, or disappears
/// after it was seen live.
///
/// A `.pin` lease is served like a run lease: the app's background-wait pins are
/// ``MacVMManager/holdForBackgroundWait(_:)``, keyed by session, which no port call reaches.
/// Leases carry generation 0: a VZ instance has no generation yet (the engine's `WorkspaceStarted`).
public actor MacVMWorkspaceExecProvider: WorkspaceExecProvider {
    private struct Attached {
        let name: String
        let onLost: @Sendable () async -> Void
        /// Whether a change snapshot has shown the guest live since the attach, so a snapshot that
        /// predates the boot cannot settle a run.
        var seenLive: Bool
    }

    private let manager: MacVMManager
    /// What admission asks of the manager: the manager itself, or (tests) a stand-in that starts no VM.
    private let slots: any MacVMGuestSlots
    private let clock: @Sendable () -> Date
    /// The guest each held lease holds, by lease id.
    private var holds: [UUID: String] = [:]
    private var attached: [String: Attached] = [:]
    private var watcher: Task<Void, Never>?
    /// Room this provider promised or is taking but the manager does not count yet (OPT-0.7.3): one
    /// per reservation (keyed by its lease id) and one per guest start in flight (keyed by a fresh
    /// token). Read and written with no suspension point between a decision and its entry.
    private var claims: [UUID: Claim] = [:]
    private struct Claim {
        let name: String
        let os: WorkspaceGuestOS
        /// A reservation (the lease's room, until its start returns) rather than a start in flight.
        let isReservation: Bool
    }

    public init(manager: MacVMManager, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.manager = manager
        self.slots = manager
        self.clock = clock
    }

    /// The same provider over a stand-in for the manager's admission and start (tests).
    init(manager: MacVMManager, slots: any MacVMGuestSlots, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.manager = manager
        self.slots = slots
        self.clock = clock
    }

    /// Reservations outstanding, and starts in flight (tests).
    var reservationCount: Int { claims.values.filter(\.isReservation).count }
    var startsInFlight: Int { claims.values.filter { !$0.isReservation }.count }

    deinit { watcher?.cancel() }

    /// Leases this provider currently holds on the guest `name`.
    public func holdCount(_ name: String) -> Int { holds.values.filter { $0 == name }.count }

    // MARK: WorkspaceLeasing

    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        let vm = try Self.guest(of: spec)
        // Any acquire but a reserved lease's own counts every outstanding reservation as taken
        // (OPT-0.7.3); with none outstanding nothing is read from the manager and nothing waits.
        let token = UUID()
        if claims.values.contains(where: \.isReservation) {
            let admission = await slots.admission()
            let holders = await slotHolders()
            guard hasRoom(for: vm.name, os: vm.guestOS, admission, holders, countingStarts: false)
            else { throw MacVMError.concurrencyLimit(admission.bindingLimit(for: vm.guestOS)) }
        }
        // The start counts from here until it returns, for a reservation made while it is under way.
        claims[token] = Claim(name: vm.name, os: vm.guestOS, isReservation: false)
        defer { claims[token] = nil }
        let started = try await startGuest(vm)
        return grant(vm, started: started, owner: owner, ownerGeneration: ownerGeneration, kind: kind)
    }

    /// Ends the lease's turn on the manager exactly once (idempotent), which arms the idle timer
    /// when it was the last.
    public func release(_ lease: WorkspaceLease) async {
        guard let name = holds.removeValue(forKey: lease.id) else { return }
        await slots.finished(name: name)
    }

    // MARK: Admission (OPT-0.7.3)

    private static func guest(of spec: WorkspaceSpec) throws -> VMSpec {
        guard case .vm(let vm) = spec else {
            throw WorkspaceExecError.unsupportedSpec(spec.workspaceClass)
        }
        // The engine clones only its provisioner's default base (as its `VMWorkspaceEngine` boot).
        guard vm.baseImage.variant.isEmpty else {
            throw MacVMWorkspaceEngineError.baseVariantUnsupported(vm.baseImage)
        }
        return vm
    }

    /// The one place a guest is started: the manager's admission decides (the ceilings of
    /// ``MacVMAdmission``, with its eviction and queue), and a failure rolls its bookkeeping back.
    private func startGuest(_ vm: VMSpec) async throws -> (name: String, ipAddress: String) {
        let manager = slots
        let started = try await manager.ensureRunning(MacVMSpec(vm))
        return started
    }

    /// The lease for a started guest. The caller has no suspension point between ending a claim and
    /// this, so the room is counted by the claim, then by the hold, never by neither.
    private func grant(
        _ vm: VMSpec, started: (name: String, ipAddress: String), owner: SessionID,
        ownerGeneration: UInt64?, kind: WorkspaceLease.Kind
    ) -> WorkspaceLease {
        let lease = WorkspaceLease(
            workspace: WorkspaceID(name: vm.name, workspaceClass: vm.workspaceClass),
            physicalName: started.name, generation: 0, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: clock())
        holds[lease.id] = vm.name
        return lease
    }

    /// The names of the guests holding a slot now: live, booting or RAM-paused (a guest suspended to
    /// disk holds none, and a start resumes it into one).
    private func slotHolders() async -> Set<String> {
        Set(await slots.runningVMs().filter { !$0.suspendedToDisk }.map(\.name))
    }

    /// Whether one more guest `name` of `os` fits beside everything promised, by the rule the engine
    /// admits with (``MacVMAdmission/hasSlot(for:)``) over the engine's own occupancy plus the
    /// claims whose guest it does not count yet. A guest that holds a slot, or that a claim already
    /// holds the room for (a second lease of the same logical name, an adoption), needs none.
    /// Synchronous: the caller read `admission` and `holders` first, so the claims are read now.
    private func hasRoom(
        for name: String, os: WorkspaceGuestOS, _ admission: MacVMAdmission, _ holders: Set<String>,
        countingStarts: Bool
    ) -> Bool {
        if holders.contains(name) { return true }
        var promised: [String: WorkspaceGuestOS] = [:]
        for claim in claims.values where (claim.isReservation || countingStarts)
            && !holders.contains(claim.name) {
            promised[claim.name] = claim.os
        }
        if promised[name] != nil { return true }
        var occupied = admission.occupied
        for promisedOS in promised.values { occupied[promisedOS, default: 0] += 1 }
        return MacVMAdmission(
            totalLimit: admission.totalLimit, macOSLimit: admission.macOSLimit,
            occupied: occupied, waiting: admission.waiting).hasSlot(for: os)
    }

    public func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        guard holds[lease.id] != nil else { return nil }
        let attachment = WorkspaceRunAttachment(id: UUID().uuidString, leaseID: lease.id)
        attached[attachment.id] = Attached(name: lease.physicalName, onLost: onLost, seenLive: false)
        watchIfNeeded()
        return attachment
    }

    // MARK: WorkspaceExecProvider

    public func detach(_ attachment: WorkspaceRunAttachment) async {
        attached[attachment.id] = nil
    }

    public func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws
        -> any ProcessHandle
    {
        guard holds[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        return try await manager.exec(lease.physicalName, exec)
    }

    public func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        guard workspace.workspaceClass.isVM else { return nil }
        let entry = await manager.runningVMs().first { $0.name == workspace.name }
        let sample = await manager.sampleResourceUsage(name: workspace.name)
        return WorkspaceExitDiagnosis(
            running: entry?.state == .running, oomKills: nil,
            sample: sample.map(\.resourceSample))
    }

    // MARK: Loss

    private func watchIfNeeded() {
        guard watcher == nil else { return }
        let manager = self.manager
        watcher = Task { [weak self] in
            for await snapshot in await manager.vmChanges() {
                guard let self else { return }
                await self.observe(snapshot)
            }
        }
    }

    /// One registry snapshot: a guest that stopped, or vanished after it was seen live, settles
    /// every run attached to it, once. (The engine's registry drops a stopped guest, so vanishing is
    /// how a stop shows.)
    func observe(_ snapshot: [MacVMEntry]) async {
        let byName = Dictionary(
            snapshot.map { ($0.name, $0.state) }, uniquingKeysWith: { _, new in new })
        var lost: [@Sendable () async -> Void] = []
        for (id, run) in attached {
            switch byName[run.name] {
            case .stopped?:
                lost.append(run.onLost)
                attached[id] = nil
            case nil:
                if run.seenLive {
                    lost.append(run.onLost)
                    attached[id] = nil
                }
            case .booting?, .running?, .suspended?:
                attached[id]?.seenLive = true
            }
        }
        for onLost in lost { await onLost() }
    }
}

// MARK: - Capacity reservation (OPT-0.7.3; the owner's decision of 2026-12-11: the VM provider only, via SPI)

/// A lease server that grants a worktree lease before its checkout is there (a logical hold) first
/// asks this provider for room, so a Mac at its VM ceiling refuses the lease up front (`.capacity`)
/// and the borrower places it on another host, instead of granting it and failing the first command.
/// The room is the manager's own admission rule, ``MacVMAdmission/hasSlot(for:)``: every live or
/// booting guest counts against the total ceiling, a macOS guest also against the macOS one, a guest
/// suspended to disk against neither; this provider adds one slot for each guest it promised
/// (a reservation) or is starting that the manager does not count yet.
///
/// The interleavings (the actor re-enters at every `await`; each decision below reads the manager
/// first and the claims after, with no suspension between reading them and entering its own claim):
/// - A second reservation while the first lease's guest is starting: the first lease's reservation is
///   still a claim, so it counts (see the note on double counting below).
/// - The start fails: the claim is untouched, the manager rolled its own bookkeeping back, so the
///   reservation still holds the room for the retry.
/// - The start succeeds: the reservation is removed and the hold entered in one synchronous step,
///   so the room is counted by the claim, then by the hold, never by neither.
/// - The reservation is released while its guest starts: it goes at once, the manager counts the
///   starting guest, and the start's success then returns an ordinary hold the caller releases.
/// - Two calls for one lease: the second reservation answers true without a second claim.
///
/// Over-counting, never under-counting: while a reserved (or ordinary) start is in flight and its
/// guest is not in the manager's registry yet (the clone, before the guest is live), both the manager
/// (a boot in flight) and the claim count it, so a reservation made in that window can be refused
/// although a slot is free. Counting names exactly needs the engine to say which names its boots
/// hold, a public change in `HydrangeaWorkspacesDarwin` that is not made here.
@_spi(HostSafety) extension MacVMWorkspaceExecProvider: WorkspaceCapacityReserving {
    public func reserveCapacity(for spec: WorkspaceSpec, leaseID: UUID) async -> Bool {
        guard case .vm(let vm) = spec else { return false }
        if claims[leaseID]?.isReservation == true { return true }
        let admission = await slots.admission()
        let holders = await slotHolders()
        // No suspension point from here to the entry.
        if claims[leaseID]?.isReservation == true { return true }
        guard hasRoom(for: vm.name, os: vm.guestOS, admission, holders, countingStarts: true)
        else { return false }
        claims[leaseID] = Claim(name: vm.name, os: vm.guestOS, isReservation: true)
        return true
    }

    public func acquireReserved(
        leaseID: UUID, _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        let vm = try Self.guest(of: spec)
        // Released meanwhile, or made for another guest: an ordinary acquire.
        guard let claim = claims[leaseID], claim.isReservation, claim.name == vm.name else {
            return try await acquire(spec, for: owner, ownerGeneration: ownerGeneration, kind: kind)
        }
        // The reservation is the claim for the whole start (a failure leaves it for the retry); the
        // start is a claim of its own too, so a reservation released meanwhile leaves the start counted.
        let token = UUID()
        claims[token] = Claim(name: vm.name, os: vm.guestOS, isReservation: false)
        defer { claims[token] = nil }
        let started = try await startGuest(vm)
        // Consumed: the reservation ends and the hold begins in this one step (it is already gone
        // when the lease was released while the guest started: the hold is then an ordinary one).
        if claims[leaseID]?.isReservation == true { claims[leaseID] = nil }
        return grant(vm, started: started, owner: owner, ownerGeneration: ownerGeneration, kind: kind)
    }

    public func releaseReservation(leaseID: UUID) async {
        if claims[leaseID]?.isReservation == true { claims[leaseID] = nil }
    }
}

/// What the provider's admission asks of the VM manager: the manager itself in the app, a stand-in
/// in tests (which must start no VM).
protocol MacVMGuestSlots: Sendable {
    func ensureRunning(_ spec: MacVMSpec) async throws -> (name: String, ipAddress: String)
    func finished(name: String) async
    func admission() async -> MacVMAdmission
    func runningVMs() async -> [MacVMEntry]
}

extension MacVMManager: MacVMGuestSlots {}
#endif

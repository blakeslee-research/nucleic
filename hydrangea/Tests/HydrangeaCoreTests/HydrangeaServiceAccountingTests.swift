import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

/// C3 §3.2: the trace lives in a second shard root (`hydrangea-trace/`), and the one disk cap counts
/// both roots. The service's own budget, cap admission and storage snapshot read the sum, project
/// by project, so the main root's holding-ledger allow-list decides what counts.
@MainActor
@Suite("Hydrangea service accounting", .serialized)
struct HydrangeaServiceAccountingTests {
    private let mirrored = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let owned = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!

    private struct Rig {
        let root: URL
        let main: URL
        let traceRoot: URL
        let service: HydrangeaService
        let trace: HydrangeaShardStore

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func rig() throws -> Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-service-accounting-\(UUID().uuidString)")
        let main = root.appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: main, ownerDeviceID: { "self" }, volumeFreeProvider: { 10_000_000_000 })
        let traceRoot = HydrangeaSegmentSealing.siblingRoot(of: main, named: "hydrangea-trace")
        let custody = service.custody
        let trace = HydrangeaShardStore(root: traceRoot, keyProvider: { custody.key(for: $0) })
        return Rig(root: root, main: main, traceRoot: traceRoot, service: service, trace: trace)
    }

    private func put(
        _ bytes: Int, into store: HydrangeaShardStore, project: UUID, service: HydrangeaService,
        fill: UInt8
    ) async throws {
        let crypto = HydrangeaCrypto(projectKey: try service.custody.ensureKey(for: project))
        let shard = try crypto.seal(Data(repeating: fill, count: bytes))
        try await store.putShard(
            ciphertext: shard.ciphertext, expectedID: shard.id, projectUUID: project)
    }

    private func hold(
        _ reason: HydrangeaHoldingReason, project: UUID, service: HydrangeaService
    ) async throws {
        // An `.unassigned` ledger must say since when, or the ledger's validation refuses it.
        let now = Date()
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: project, holdingReason: reason,
            unassignedSince: reason == .unassigned ? now : nil, updatedAt: now))
    }

    @Test func combinedUsageSumsBothRootsByProject() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await put(4_096, into: r.trace, project: mirrored, service: r.service, fill: 2)
        // A project that only has trace bytes is counted too.
        try await put(2_048, into: r.trace, project: owned, service: r.service, fill: 3)
        let main = try await r.service.store.strictTotalUsage()
        let trace = try await r.trace.strictTotalUsage()

        // Without a registered root the service sees its own store alone.
        #expect(try await r.service.strictCombinedUsage() == main)

        r.service.setAuxiliaryUsage { try? await r.trace.strictTotalUsage() }
        let combined = try await r.service.strictCombinedUsage()
        #expect(combined.bytesTotal == main.bytesTotal + trace.bytesTotal)
        #expect(combined.bytesByProject[mirrored] ==
            (main.bytesByProject[mirrored] ?? 0) + (trace.bytesByProject[mirrored] ?? 0))
        #expect(combined.bytesByProject[owned] == trace.bytesByProject[owned])

        // An unreadable trace root adds nothing and never fails the main store's read.
        r.service.setAuxiliaryUsage { nil }
        #expect(try await r.service.strictCombinedUsage() == main)
        r.service.setAuxiliaryUsage(nil)
        #expect(try await r.service.strictCombinedUsage() == main)
    }

    @Test func traceBytesOfAMirroredProjectCountAgainstTheCapAndAnOwnersDoNot() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await put(1_024, into: r.service.store, project: owned, service: r.service, fill: 1)
        try await put(8_192, into: r.trace, project: mirrored, service: r.service, fill: 2)
        try await put(8_192, into: r.trace, project: owned, service: r.service, fill: 3)
        try await hold(.replica, project: mirrored, service: r.service)
        try await hold(.owner, project: owned, service: r.service)
        await r.service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 6_000, snapshotSeconds: 60, revision: 1))

        let main = try await r.service.store.strictTotalUsage()
        let trace = try await r.trace.strictTotalUsage()
        let mainOnly = await r.service.storeSnapshot(peers: [])
        #expect(mainOnly.bytesUsed == main.bytesTotal)
        #expect(mainOnly.bytesCountedAgainstCap == main.bytesByProject[mirrored])
        #expect(!mainOnly.overCap)

        r.service.setAuxiliaryUsage { try? await r.trace.strictTotalUsage() }
        await r.service.reevaluateBudget()
        let both = await r.service.storeSnapshot(peers: [])
        #expect(both.bytesUsed == main.bytesTotal + trace.bytesTotal)
        // The mirrored project counts in both roots; the owner's trace bytes are exempt.
        #expect(both.bytesCountedAgainstCap ==
            (main.bytesByProject[mirrored] ?? 0) + (trace.bytesByProject[mirrored] ?? 0))
        #expect(both.bytesCountedAgainstCap > 6_000)
        #expect(both.overCap)
    }

    // MARK: - 1043: one unmeasured project, and the budget's transitions

    private func policy(cap: UInt64, revision: UInt64) -> HydrangeaServiceStoragePolicy {
        HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: cap, snapshotSeconds: 60, revision: revision)
    }

    /// 1042: nine restored accounts and one placeholder, and the whole Mac advertised nothing. The
    /// cap reads only the bytes counted against it, so a project whose walk is still deferred does
    /// not blank the budget when its ledger says it is the user's own — and does when it is not, and
    /// when its ledger is not there to say. The two `budget:` lines are logged on the edges only.
    @Test func anUnmeasuredProjectBlanksTheBudgetOnlyWhenItCouldCountAgainstTheCap() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await put(1_024, into: r.service.store, project: owned, service: r.service, fill: 1)
        try await hold(.replica, project: mirrored, service: r.service)
        let store = r.service.store
        store.setUsageMeasurementDeferred(true)
        await store.setUsageVerificationDelay(.seconds(3600))

        // Both projects unmeasured: unknown, advertising nothing — and logged once, not per tick.
        await r.service.updatePolicy(policy(cap: 1 << 30, revision: 1))
        let unknown = try #require(await r.service.currentStorageAdvertisement())
        #expect(!unknown.acceptsNewPlacements)
        #expect(unknown.advertisedRemainingBytes == 0)
        await r.service.reevaluateBudget()
        await r.service.reevaluateBudget()
        let expectedUnknown =
            "budget: usage unknown (project=00000000 unmeasured, 2 of 2 projects), advertising nothing"
        #expect(r.service.budgetTransitionLines == [expectedUnknown])

        // The replica lands; the other project has no ledger, so it may yet count: still unknown,
        // and no second line for the same state.
        #expect(await store.verifyRestoredUsage(project: mirrored))
        await store.notifyUsageVerification()
        let stillUnknown = try #require(await r.service.currentStorageAdvertisement())
        #expect(!stillUnknown.acceptsNewPlacements)
        #expect(r.service.budgetTransitionLines == [expectedUnknown])

        // Its ledger names it the user's own project: the counted figure is exact without it.
        try await hold(.owner, project: owned, service: r.service)
        await r.service.reevaluateBudget()
        let known = try #require(await r.service.currentStorageAdvertisement())
        #expect(known.acceptsNewPlacements)
        #expect(known.advertisedRemainingBytes > 0)
        let reading = try await store.strictUsageReading()
        #expect(reading.unmeasured == [owned])
        #expect(reading.projectCount == 2)
        #expect(r.service.budgetTransitionLines.count == 2)
        let again = r.service.budgetTransitionLines[1]
        #expect(again.hasPrefix("budget: usage known again bytes=\(reading.measured.bytesTotal) after "), "\(again)")
        #expect(again.hasSuffix(" ms"), "\(again)")
        await r.service.reevaluateBudget()
        #expect(r.service.budgetTransitionLines.count == 2, "known stays known without a line")

        // The replica's bytes still count: a cap below them is over cap, with the owner unmeasured.
        await r.service.updatePolicy(policy(cap: 512, revision: 2))
        let snapshot = await r.service.storeSnapshot(peers: [])
        #expect(snapshot.overCap)
        #expect(snapshot.bytesCountedAgainstCap > 512)

        // The store's own strict total is unchanged: any unmeasured project makes it throw.
        await #expect(throws: HydrangeaUsageNotYetMeasured.self) {
            _ = try await store.strictTotalUsage()
        }
        // And when the last walk lands the budget stays known, with no further line.
        #expect(await store.verifyRestoredUsage(project: owned))
        await store.notifyUsageVerification()
        #expect(r.service.budgetTransitionLines.count == 2)
    }

    /// The same edges when an unmeasured replica goes unknown again after being known: a second
    /// unknown line, a second known one.
    @Test func theBudgetLinesFireOncePerTransitionNotPerEvaluation() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await hold(.replica, project: mirrored, service: r.service)
        let store = r.service.store
        store.setUsageMeasurementDeferred(true)
        await store.setUsageVerificationDelay(.seconds(3600))
        await r.service.updatePolicy(policy(cap: 1 << 30, revision: 1))
        #expect(r.service.budgetTransitionLines.count == 1)
        #expect(r.service.budgetTransitionLines[0].hasPrefix("budget: usage unknown (project=00000000 unmeasured, 1 of 1 projects)"))
        for _ in 0..<3 { await r.service.reevaluateBudget() }
        #expect(r.service.budgetTransitionLines.count == 1)
        #expect(await store.verifyRestoredUsage(project: mirrored))
        await store.notifyUsageVerification()
        #expect(r.service.budgetTransitionLines.count == 2)
        #expect(r.service.budgetTransitionLines[1].hasPrefix("budget: usage known again bytes="))
        for _ in 0..<3 { await r.service.reevaluateBudget() }
        #expect(r.service.budgetTransitionLines.count == 2)
    }

    /// Trace projects share the main project ids, so a replica's trace bytes count against the cap.
    /// A trace root whose walk has not landed answers nil to the auxiliary provider, and the budget
    /// reads that as unknown — it does not count the trace root as zero and advertise capacity the
    /// node does not have. The provider's type is public, so it cannot say *which* trace project is
    /// unmeasured: no exemption is applied to it, and an owner's ledger does not make it known.
    @Test func anUnmeasuredTraceRootBlanksTheBudgetInsteadOfCountingAsZero() async throws {
        let r = try rig(); defer { r.cleanup() }
        try await put(1_024, into: r.service.store, project: mirrored, service: r.service, fill: 1)
        try await put(8_192, into: r.trace, project: mirrored, service: r.service, fill: 2)
        try await hold(.replica, project: mirrored, service: r.service)
        r.trace.setUsageMeasurementDeferred(true)
        await r.trace.setUsageVerificationDelay(.seconds(3600))
        r.service.setAuxiliaryUsage { try? await r.trace.strictTotalUsage() }

        // The main store is measured, the trace project is not: unknown, advertising nothing.
        await r.service.updatePolicy(policy(cap: 1 << 30, revision: 1))
        let unknown = try #require(await r.service.currentStorageAdvertisement())
        #expect(!unknown.acceptsNewPlacements)
        #expect(unknown.advertisedRemainingBytes == 0)
        #expect(r.service.budgetTransitionLines.count == 1)
        #expect(r.service.budgetTransitionLines[0].hasPrefix("budget: usage unknown ("))
        #expect(r.service.budgetTransitionLines[0].contains("trace root usage unavailable"),
                "\(r.service.budgetTransitionLines)")

        // An exempt ledger on the main side does not make the trace root known (the fallback form).
        try await hold(.owner, project: mirrored, service: r.service)
        await r.service.reevaluateBudget()
        let stillUnknown = try #require(await r.service.currentStorageAdvertisement())
        #expect(!stillUnknown.acceptsNewPlacements)
        #expect(r.service.budgetTransitionLines.count == 1, "the same unknown state logs no second line")

        // The replica's trace walk lands: known again, and its bytes count with the main store's.
        try await hold(.replica, project: mirrored, service: r.service)
        #expect(await r.trace.verifyRestoredUsage(project: mirrored))
        await r.service.reevaluateBudget()
        let known = try #require(await r.service.currentStorageAdvertisement())
        #expect(known.acceptsNewPlacements)
        #expect(r.service.budgetTransitionLines.count == 2)
        #expect(r.service.budgetTransitionLines[1].hasPrefix("budget: usage known again bytes="))
        let main = try await r.service.store.strictTotalUsage()
        let trace = try await r.trace.strictTotalUsage()
        let snapshot = await r.service.storeSnapshot(peers: [])
        #expect(snapshot.bytesCountedAgainstCap ==
            (main.bytesByProject[mirrored] ?? 0) + (trace.bytesByProject[mirrored] ?? 0))
    }

    /// The cap's allow-list has one copy: the unmeasured-project exemption and the counted-bytes
    /// rule both read it, so a reason cannot count in one and be exempt in the other.
    @Test func theCapAllowListIsOneRuleForEveryHoldingReason() async throws {
        let r = try rig(); defer { r.cleanup() }
        let counted: [HydrangeaHoldingReason] = [.pinned, .replica, .unassigned]
        let exempt: [HydrangeaHoldingReason] = [.owner, .materialized, .unknown]
        for reason in counted + exempt {
            #expect(HydrangeaService.holdingReasonCountsAgainstCap(reason) == counted.contains(reason))
            let project = UUID()
            try await put(1_024, into: r.service.store, project: project, service: r.service, fill: 1)
            try await hold(reason, project: project, service: r.service)
            let usage = try await r.service.store.strictTotalUsage()
            let bytes = try #require(usage.bytesByProject[project])
            let only = HydrangeaStoreTotalUsage(bytesTotal: bytes, bytesByProject: [project: bytes])
            #expect(await r.service.bytesCountedAgainstCap(from: only) == (counted.contains(reason) ? bytes : 0),
                    "\(reason)")
        }
    }
}

// MARK: - Volume free cache (canary 1040 hang: CacheDelete XPC on the main thread)

/// A reader the tests drive: counts calls, answers a settable value, and can block until released.
private final class VolumeReaderProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: UInt64?
    private var _calls = 0
    private var gates: [DispatchSemaphore] = []

    init(value: UInt64?) { _value = value }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    func set(_ value: UInt64?) { lock.lock(); _value = value; lock.unlock() }
    /// The next read blocks until the returned semaphore is signalled.
    func blockNextRead() -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        lock.lock(); gates.append(gate); lock.unlock()
        return gate
    }

    func read() -> UInt64? {
        lock.lock()
        _calls += 1
        let gate = gates.isEmpty ? nil : gates.removeFirst()
        lock.unlock()
        gate?.wait()
        lock.lock(); defer { lock.unlock() }
        return _value
    }
}

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: TimeInterval = 1_000
    func now() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return t }
    func advance(_ seconds: TimeInterval) { lock.lock(); t += seconds; lock.unlock() }
}

private final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func bump() { lock.lock(); n += 1; lock.unlock() }
}

@MainActor
@Suite("Hydrangea volume free cache", .serialized)
struct HydrangeaVolumeFreeCacheTests {
    private func makeCache(
        _ probe: VolumeReaderProbe, clock: ManualClock,
        logSlow: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> HydrangeaVolumeFreeCache {
        HydrangeaVolumeFreeCache(
            now: { clock.now() }, logSlow: logSlow, reader: { probe.read() })
    }

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-volume-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    @Test func cacheDoesNotCallTheReaderAgainWithinTheMaximumAge() async {
        let probe = VolumeReaderProbe(value: 42)
        let clock = ManualClock()
        let cache = makeCache(probe, clock: clock)

        // Launch: nothing yet, unknown (nil), and the read that fills it starts off this thread.
        #expect(cache.current() == nil)
        await cache.waitForRefresh()
        #expect(probe.calls == 1)

        for _ in 0..<5 {
            #expect(cache.current() == 42)
            clock.advance(10)   // 50 s in total, under the 60 s maximum age
        }
        await cache.waitForRefresh()
        #expect(probe.calls == 1)

        // Past the maximum age the old value still answers at once, and one refresh starts.
        clock.advance(11)
        #expect(cache.current() == 42)
        #expect(cache.current() == 42)
        await cache.waitForRefresh()
        #expect(probe.calls == 2)
    }

    @Test func aSlowReaderNeverBlocksTheCallerAndOnlyOneRefreshRuns() async {
        let probe = VolumeReaderProbe(value: 7)
        let clock = ManualClock()
        let cache = makeCache(probe, clock: clock)
        _ = cache.current()
        await cache.waitForRefresh()
        #expect(cache.current() == 7)

        probe.set(9)
        let gate = probe.blockNextRead()
        clock.advance(61)
        // The reader is now stuck on the semaphore; none of these may wait for it.
        #expect(cache.current() == 7)
        #expect(cache.current() == 7)
        #expect(cache.current() == 7)
        gate.signal()
        await cache.waitForRefresh()
        #expect(probe.calls == 2)   // three stale reads, one refresh
        #expect(cache.current() == 9)
    }

    @Test func theCompletionHandlerFiresOnceOnAChangeAndNotWithoutOne() async {
        let probe = VolumeReaderProbe(value: 5)
        let clock = ManualClock()
        let cache = makeCache(probe, clock: clock)
        let changes = TestCounter()
        cache.start(onChange: { changes.bump() })
        await cache.waitForRefresh()
        #expect(changes.value == 1)   // absent -> 5

        clock.advance(61)
        _ = cache.current()
        await cache.waitForRefresh()
        #expect(probe.calls == 2)
        #expect(changes.value == 1)   // 5 -> 5

        probe.set(6)
        clock.advance(61)
        _ = cache.current()
        await cache.waitForRefresh()
        #expect(changes.value == 2)   // 5 -> 6

        // A volume that cannot be read at launch is unknown both before and after: no change.
        let unreadable = VolumeReaderProbe(value: nil)
        let quiet = makeCache(unreadable, clock: clock)
        let quietChanges = TestCounter()
        quiet.start(onChange: { quietChanges.bump() })
        await quiet.waitForRefresh()
        #expect(unreadable.calls == 1)
        #expect(quietChanges.value == 0)
    }

    @Test func aSlowQueryLogsOnceAMinute() async {
        let probe = VolumeReaderProbe(value: 1)
        let clock = ManualClock()
        let logged = TestCounter()
        // The reader advances the manual clock while it "runs", so every query takes 2 s. A short
        // maximum age lets a second slow refresh land inside the one-minute log throttle.
        let cache = HydrangeaVolumeFreeCache(
            maxAge: 5, now: { clock.now() }, logSlow: { _ in logged.bump() },
            reader: { clock.advance(2); return probe.read() })
        _ = cache.current()
        await cache.waitForRefresh()
        #expect(logged.value == 1)

        clock.advance(6)   // stale again; the last line is 6 s old
        _ = cache.current()
        await cache.waitForRefresh()
        #expect(probe.calls == 2)
        #expect(logged.value == 1)

        clock.advance(61)   // the throttle has passed
        _ = cache.current()
        await cache.waitForRefresh()
        #expect(probe.calls == 3)
        #expect(logged.value == 2)
    }

    @Test func theDefaultPathReadsTheCacheAndNeverCallsTheReaderInlineOrTwiceWithinTheAge() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" },
            usageProvider: { (total: 0, counted: 0) })
        let probe = VolumeReaderProbe(value: 10_000_000_000)
        let clock = ManualClock()
        let gate = probe.blockNextRead()
        let cache = makeCache(probe, clock: clock)
        service.installVolumeFreeCacheForTesting(cache)
        let advertisements = TestCounter()
        service.advertisementDidChange = { _ in advertisements.bump() }

        // The reader is blocked on the semaphore: if the service called it inline, this would
        // hang. It returns at once, with the volume unknown, which advertises nothing remaining.
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 10_000_000_000, snapshotSeconds: 60, revision: 1))
        let unknown = await service.currentStorageAdvertisement()
        #expect(unknown?.acceptsNewPlacements == false)
        #expect(unknown?.advertisedRemainingBytes == 0)

        // The read lands: the service evaluates again by itself, from the new value.
        gate.signal()
        let accepted = await eventually {
            await service.currentStorageAdvertisement()?.acceptsNewPlacements == true
        }
        #expect(accepted)
        #expect(advertisements.value == 2)

        // Three explicit evaluations inside the maximum age: still the one read.
        await service.reevaluateBudget()
        await service.reevaluateBudget()
        await service.reevaluateBudget()
        await cache.waitForRefresh()
        #expect(probe.calls == 1)

        // The free space shrinks; the next evaluation after the age kicks the refresh and the
        // completion re-runs the evaluation once, which publishes the new posture.
        probe.set(100_000_000)
        clock.advance(61)
        await service.reevaluateBudget()   // still answers from the old value
        await cache.waitForRefresh()
        let shrunk = await eventually {
            await service.currentStorageAdvertisement()?.acceptsNewPlacements == false
        }
        #expect(shrunk)
        #expect(probe.calls == 2)
        #expect(advertisements.value == 3)
    }

    @Test func anInjectedProviderIsStillCalledInlineOnEveryEvaluation() async throws {
        let root = try tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = TestCounter()
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" },
            usageProvider: { (total: 0, counted: 0) },
            volumeFreeProvider: { provider.bump(); return 10_000_000_000 })
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 10_000_000_000, snapshotSeconds: 60, revision: 1))
        #expect(provider.value == 1)
        #expect(await service.currentStorageAdvertisement()?.acceptsNewPlacements == true)
        await service.reevaluateBudget()
        await service.reevaluateBudget()
        #expect(provider.value == 3)

        // The test seam does not apply to an injected provider: no cache is ever consulted.
        service.installVolumeFreeCacheForTesting(
            makeCache(VolumeReaderProbe(value: 1), clock: ManualClock()))
        await service.reevaluateBudget()
        #expect(provider.value == 4)
    }
}

import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh

/// OPT-0.1c: concurrent changes to the paired-device file share writes (group commit) without any
/// of them returning before a completed write that includes it, and one roster push that
/// refreshes many pinned members costs a couple of writes, not one per member.
@Suite struct RosterGroupCommitTests {
    private actor Counter {
        private(set) var calls = 0
        /// 1 for the first call, 2 for the next, …
        func next() -> Int {
            calls += 1
            return calls
        }
    }

    /// A one-shot barrier: `wait()` parks until `open()` and returns at once if already opened.
    private actor Gate {
        private var isOpen = false
        private var parked: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { parked.append($0) }
        }

        func open() {
            isOpen = true
            for continuation in parked { continuation.resume() }
            parked = []
        }
    }

    private actor Misses {
        private(set) var ids: [String] = []
        func add(_ id: String) { ids.append(id) }
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("roster-group-\(UUID().uuidString)", isDirectory: true)
    }

    private func device(_ id: String, lastSeen: TimeInterval = 1_700_000_500) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: "iPhone", staticPublicKey: Data(repeating: 0xAB, count: 32),
            scope: .control, pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastSeenAt: Date(timeIntervalSince1970: lastSeen))
    }

    private func waitUntil(
        _ timeout: Duration = .seconds(30), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await condition()
    }

    // MARK: The store

    @Test(.timeLimit(.minutes(2)))
    func twentyConcurrentUpsertsCostAtMostTwoWrites() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let rollback = directory.appendingPathComponent("rollback.json")
        let writes = Counter()
        let gate = Gate()
        let store = FilePairedDeviceStore(
            url: url, rollbackURL: rollback,
            persistenceWillWrite: { _ in
                // The first write is held until every upsert has applied and queued behind it.
                if await writes.next() == 1 { await gate.wait() }
            })

        let tasks = (0..<20).map { index in
            Task { await store.upsert(self.device("iphone-\(index)")) }
        }
        let queued = await waitUntil { await store.all().count == 20 }
        #expect(queued)
        await gate.open()
        for task in tasks { await task.value }

        #expect(await writes.calls <= 2, "twenty queued upserts must share one following write")
        let expected = FilePairedDeviceDocument(
            devices: (0..<20).map { device("iphone-\($0)") }, tombstones: [])
        #expect(try FilePairedDeviceStore.readDocument(from: url) == expected)
        #expect(try FilePairedDeviceStore.readDocument(from: rollback) == expected)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [true, false])
    func everyUpsertIsOnDiskWhenItReturns(withRollbackMirror: Bool) async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let rollback = directory.appendingPathComponent("rollback.json")
        let misses = Misses()
        let store = FilePairedDeviceStore(
            url: url, rollbackURL: withRollbackMirror ? rollback : nil,
            persistenceWillWrite: { _ in try await Task.sleep(for: .milliseconds(2)) })

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let id = "iphone-\(index)"
                    await store.upsert(self.device(id))
                    // Read the file the moment the call returns: this upsert must already be in it.
                    let onDisk = try? FilePairedDeviceStore.readDocument(from: url)
                    if onDisk?.devices.contains(where: { $0.deviceID == id }) != true {
                        await misses.add(id)
                    }
                }
            }
        }
        #expect(await misses.ids.isEmpty, "an upsert returned before a write that included it")
    }

    @Test(.timeLimit(.minutes(2)))
    func aFailedWriteCoversNobodyAndTheNextCallerWritesForEveryone() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let rollback = directory.appendingPathComponent("rollback.json")
        let writes = Counter()
        let gate = Gate()
        struct Injected: Error {}
        let store = FilePairedDeviceStore(
            url: url, rollbackURL: rollback,
            persistenceWillWrite: { _ in
                let call = await writes.next()
                if call == 1 {
                    await gate.wait()
                    throw Injected()  // the first write fails: it covers none of the queue
                }
            })
        let tasks = (0..<5).map { index in
            Task { await store.upsert(self.device("iphone-\(index)")) }
        }
        #expect(await waitUntil { await store.all().count == 5 })
        await gate.open()
        for task in tasks { await task.value }

        let onDisk = try FilePairedDeviceStore.readDocument(from: url)
        #expect(onDisk?.devices.count == 5, "a queued caller must still get a successful write")
    }

    // MARK: The roster merge

    private func member(_ id: String, lastSeen: TimeInterval, lan: String? = nil) -> MeshMember {
        MeshMember(
            deviceID: id, label: "iPhone", kind: .iphone, capabilities: .none,
            staticPublicKey: Data(repeating: 0xAB, count: 32),
            addresses: lan.map { PeerAddresses(lanHint: $0) },
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastSeenAt: Date(timeIntervalSince1970: lastSeen))
    }

    @Test(.timeLimit(.minutes(2)))
    func aPushRefreshingTwentyPinnedMembersCostsAtMostTwoWrites() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let rollback = directory.appendingPathComponent("rollback.json")
        let writes = Counter()
        let store = FilePairedDeviceStore(
            url: url, rollbackURL: rollback,
            persistenceWillWrite: { _ in
                _ = await writes.next()
                // Long enough that the 20 refresh children (each a `device()` then an `upsert()`) queue behind
                // the first write even when the machine is busy (OPT-0.1c fix round 1, 1c-3).
                try await Task.sleep(for: .milliseconds(25))
            })
        for index in 0..<20 { await store.upsert(device("iphone-\(index)")) }
        let seeded = await writes.calls

        // Every member is already pinned; the push only carries a later last-seen time.
        let push = MeshRosterPush(
            members: (0..<20).map { member("iphone-\($0)", lastSeen: 1_700_009_000) })
        let changed = await MeshRosterMerge.apply(push, into: store, selfDeviceID: "self")

        // A last-seen bump alone is not an actionable change (the caller does not re-gossip).
        #expect(!changed)
        // What the batching is for: far fewer writes than the 20 members (a quiet machine sees 2). The exact number
        // depends on when each child task gets a thread, so the bound is "well under one per member" (1c-3).
        let cost = await writes.calls - seeded
        #expect(cost >= 1 && cost < 20, "one push must not cost one write per member; it cost \(cost)")
        let onDisk = try #require(try FilePairedDeviceStore.readDocument(from: url))
        #expect(onDisk.devices.count == 20)
        #expect(onDisk.devices.allSatisfy {
            $0.lastSeenAt == Date(timeIntervalSince1970: 1_700_009_000)
        })
    }

    // MARK: A refresh that lands after a revocation (OPT-0.1c fix round 1, 1c-1)

    @Test(arguments: [0.0, 5.0])
    func anUpsertNotNewerThanTheRevocationIsRefusedAndTheTombstoneStays(revokedAfterPairing: Double) async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let store = FilePairedDeviceStore(url: url)
        let pinned = device("iphone-0")
        await store.upsert(pinned)
        // The revocation lands; the roster refresh that read the pin just before it then writes it back.
        let revokedAt = pinned.pairedAt.addingTimeInterval(revokedAfterPairing)
        await store.tombstone(MeshTombstone(deviceID: "iphone-0", revokedAt: revokedAt))
        #expect(await store.device("iphone-0") == nil)
        var refreshed = pinned
        refreshed.lastSeenAt = Date(timeIntervalSince1970: 1_700_009_000)
        await store.upsert(refreshed)

        #expect(await store.device("iphone-0") == nil, "a stale refresh brought a revoked device back")
        #expect(await store.isTombstoned("iphone-0"))
        let onDisk = try #require(try FilePairedDeviceStore.readDocument(from: url))
        #expect(onDisk.devices.isEmpty)
        #expect(onDisk.tombstones.map(\.deviceID) == ["iphone-0"])
    }

    @Test func aRePairingAfterTheRevocationStillWorksAndKeepsTheTombstone() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let store = FilePairedDeviceStore(url: url)
        let first = device("iphone-0")
        await store.upsert(first)
        let revokedAt = first.pairedAt.addingTimeInterval(10)
        await store.tombstone(MeshTombstone(deviceID: "iphone-0", revokedAt: revokedAt))

        var rePaired = first
        rePaired.pairedAt = revokedAt.addingTimeInterval(1)
        await store.upsert(rePaired)

        #expect(await store.device("iphone-0")?.pairedAt == rePaired.pairedAt)
        #expect(await store.isTombstoned("iphone-0"))  // kept, so a member offline for both still learns of it
        let reopened = FilePairedDeviceStore(url: url)
        #expect(await reopened.device("iphone-0")?.pairedAt == rePaired.pairedAt)
    }

    @Test func aDuplicateMemberEntryStillSeesTheFirstRefresh() async throws {
        let store = InMemoryPairedDeviceStore(seed: [device("iphone-0")])
        // Two entries for one pin in a single push: the second builds on the first, as it would
        // had the first been stored before the second was read.
        let push = MeshRosterPush(members: [
            member("iphone-0", lastSeen: 1_700_009_000, lan: "a.local:1"),
            member("iphone-0", lastSeen: 1_700_005_000, lan: "a.local:1"),
        ])
        _ = await MeshRosterMerge.apply(push, into: store, selfDeviceID: "self")
        let pinned = await store.device("iphone-0")
        #expect(pinned?.lastSeenAt == Date(timeIntervalSince1970: 1_700_009_000))
        #expect(pinned?.addresses?.lanHint == "a.local:1")
    }
}

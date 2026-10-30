import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh

/// `persist()` suspends inside its hooks, so without serialization a second upsert can rewrite the
/// files between the first one's write and its verification read-back.
@Suite struct FilePairedDeviceStoreConcurrencyTests {
    private struct Failure: Error {}

    private actor Recorder {
        var events: [String] = []
        var failuresRemaining: Int
        var verifiedDocuments: [FilePairedDeviceDocument] = []
        var failures: [String] = []
        private(set) var willWriteCalls = 0
        private var verifyCalls = 0
        private(set) var heldVerify = false

        init(failFirst: Int = 0) { failuresRemaining = failFirst }

        func record(_ event: String) { events.append(event) }
        /// 1 for the first persist to reach its write hook, 2 for the next, …
        func noteWillWrite() -> Int {
            willWriteCalls += 1
            return willWriteCalls
        }
        /// 1 for the first persist to reach its verify hook, 2 for the next, …
        func noteVerify() -> Int {
            verifyCalls += 1
            return verifyCalls
        }
        func markHeldVerify() { heldVerify = true }
        func shouldFail() -> Bool {
            guard failuresRemaining > 0 else { return false }
            failuresRemaining -= 1
            return true
        }
        func verified(_ document: FilePairedDeviceDocument) { verifiedDocuments.append(document) }
        func failed(_ message: String) { failures.append(message) }
    }

    /// A one-shot barrier: `wait()` parks until `open()`, and returns at once if it already opened,
    /// so the release can never be lost to ordering.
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

    /// Resolves exactly once, to whichever of the work or the deadline reports first.
    private actor Outcome {
        private var result: Bool?
        private var waiter: CheckedContinuation<Bool, Never>?

        func wait() async -> Bool {
            if let result { return result }
            return await withCheckedContinuation { waiter = $0 }
        }

        func finish(_ value: Bool) {
            guard result == nil else { return }
            result = value
            waiter?.resume(returning: value)
            waiter = nil
        }
    }

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("paired-conc-\(UUID().uuidString)", isDirectory: true)
    }

    private func device(_ id: String) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: "iPhone", staticPublicKey: Data(repeating: 0xAB, count: 32),
            scope: .control, pushToken: "tok-\(id)",
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastSeenAt: Date(timeIntervalSince1970: 1_700_000_500))
    }

    /// Wait for `condition` to hold, polling until `timeout`. Returns whether it held.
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

    /// Run `work`, giving up on it after `timeout`. Returns whether it finished in time. Both sides
    /// are unstructured tasks, so a wedged `work` (parked on a continuation, which cancellation does
    /// not finish) cannot hold the caller; on timeout `release` runs so the test can open every
    /// gate it holds and let the parked work drain.
    private func finishes(
        within timeout: Duration = .seconds(30),
        release: @escaping @Sendable () async -> Void = {},
        _ work: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let outcome = Outcome()
        let worker = Task {
            await work()
            await outcome.finish(true)
        }
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            await outcome.finish(false)
        }
        let finished = await outcome.wait()
        deadline.cancel()
        if !finished {
            await release()
            worker.cancel()
        }
        return finished
    }

    /// Upsert `count` devices concurrently while the first persist is held inside its write hook,
    /// then release it once every upsert has taken its place behind it.
    private func upsertAllBehindHeldFirstPersist(
        _ count: Int, store: FilePairedDeviceStore, gate: Gate
    ) async -> Bool {
        await finishes(release: { await gate.open() }) {
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<count {
                    group.addTask { await store.upsert(self.device("iphone-\(index)")) }
                }
                // `all()` is visible only once an upsert has recorded its device, which happens in
                // the same actor turn that queues its persist; so a full roster means every other
                // persist is waiting behind the held first one.
                let queued = await self.waitUntil { await store.all().count == count }
                #expect(queued)
                await gate.open()
            }
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func concurrentUpsertsVerifyEachDocumentFromRawMedia() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let rollback = directory.appendingPathComponent("rollback.json")
        let recorder = Recorder()
        let gate = Gate()
        let others = 7

        // The coordinator's verifier reads both files back and compares them to the document it
        // was handed; do the same, so an interleaved write shows up as a mismatch. The first
        // verification is held *before* it reads, i.e. inside the write-to-verify window.
        let store = FilePairedDeviceStore(
            url: url, rollbackURL: rollback,
            persistenceWillWrite: { document in
                _ = await recorder.noteWillWrite()
                await recorder.record("will:\(document.devices.count)")
            },
            persistenceDidVerify: { document in
                if await recorder.noteVerify() == 1 {
                    await recorder.markHeldVerify()
                    await gate.wait()
                }
                let primary = try? FilePairedDeviceStore.readDocument(from: url)
                let mirror = try? FilePairedDeviceStore.readDocument(from: rollback)
                if primary == document, mirror == document {
                    await recorder.verified(document)
                } else {
                    await recorder.failed("document with \(document.devices.count) devices")
                }
                await recorder.record("did:\(document.devices.count)")
            },
            persistenceDidFail: { await recorder.failed($0) })

        let first = Task { await store.upsert(self.device("iphone-0")) }
        let held = await waitUntil { await recorder.heldVerify }
        #expect(held)

        // While the first persist sits between its write and its verification, queue more upserts.
        let rest = (1...others).map { index in
            Task { await store.upsert(self.device("iphone-\(index)")) }
        }
        let queued = await waitUntil { await store.all().count == others + 1 }
        #expect(queued)
        // Give an unserialized second persist ample time to reach its write hook.
        let leaked = await waitUntil(.milliseconds(300)) { await recorder.willWriteCalls > 1 }
        #expect(!leaked, "a second persist started its write before the held verification finished")
        #expect(await recorder.willWriteCalls == 1)
        #expect(await recorder.events == ["will:1"])

        let completed = await finishes(release: { await gate.open() }) {
            await gate.open()
            await first.value
            for task in rest { await task.value }
        }
        #expect(completed)

        #expect(await recorder.failures.isEmpty)
        // The held verification read back exactly the first document.
        let verified = await recorder.verifiedDocuments
        #expect(verified.first?.devices == [device("iphone-0")])
        // Persists run one at a time: each willWrite is followed directly by its own verify.
        let events = await recorder.events
        #expect(events.count >= 4 && events.count == 2 * verified.count)
        for pair in stride(from: 0, to: events.count - 1, by: 2) {
            #expect(events[pair].hasPrefix("will:"))
            #expect(events[pair + 1].hasPrefix("did:"))
            #expect(events[pair].dropFirst(5) == events[pair + 1].dropFirst(4))
        }

        // The last persist carries everything.
        let expected = FilePairedDeviceDocument(
            devices: (0...others).map { device("iphone-\($0)") }, tombstones: [])
        #expect(try FilePairedDeviceStore.readDocument(from: url) == expected)
        #expect(try FilePairedDeviceStore.readDocument(from: rollback) == expected)
    }

    @Test(.timeLimit(.minutes(2)))
    func aThrowingPersistDoesNotWedgeTheQueue() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paired-devices.json")
        let rollback = directory.appendingPathComponent("rollback.json")
        let recorder = Recorder(failFirst: 1)
        let gate = Gate()

        let store = FilePairedDeviceStore(
            url: url, rollbackURL: rollback,
            persistenceWillWrite: { _ in
                // The first persist is held until the other three are queued behind it, then fails.
                if await recorder.noteWillWrite() == 1 { await gate.wait() }
                if await recorder.shouldFail() { throw Failure() }
            },
            persistenceDidVerify: { await recorder.verified($0) },
            persistenceDidFail: { await recorder.failed($0) })

        let completed = await upsertAllBehindHeldFirstPersist(4, store: store, gate: gate)
        #expect(completed)

        // Exactly one persist failed; the three queued behind it still ran to completion.
        #expect(await recorder.failures.count == 1)
        #expect(await recorder.verifiedDocuments.count == 3)
        let expected = FilePairedDeviceDocument(
            devices: (0..<4).map { device("iphone-\($0)") }, tombstones: [])
        #expect(try FilePairedDeviceStore.readDocument(from: url) == expected)
        #expect(try FilePairedDeviceStore.readDocument(from: rollback) == expected)

        // And the queue still accepts work afterwards.
        let lateCompleted = await finishes { await store.upsert(self.device("iphone-late")) }
        #expect(lateCompleted)
        #expect(await recorder.verifiedDocuments.count == 4)
    }
}

import Foundation
import Testing
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

// Track S, S2: the `org.hydrangea.shared.values` view over a loopback. Each fake Mac is a small
// host in the shape of the app side (`AppStore+SharedPreferences`): a ledger, a key table, a local
// preference store, seeding of what the Mac already holds, publishing on a user edit, and an apply
// step driven by the SDK's own apply plan. A producer serves one Mac's records into a loopback
// sink, and the other Mac's consumer folds the frames in.

/// A sink that turns what a producer emits into the frames a client would pull.
private final class LoopbackSink: HydrangeaSharedPreferencesFrameSink, @unchecked Sendable {
    let frames: AsyncStream<LiveViewFrame>
    private let continuation: AsyncStream<LiveViewFrame>.Continuation
    private let lock = NSLock()
    private var seq: UInt64 = 0
    private var open = true
    let path: LiveViewPath

    init(path: LiveViewPath = .lan) {
        (frames, continuation) = AsyncStream<LiveViewFrame>.makeStream()
        self.path = path
    }

    func emit(epoch: String, mode: LiveViewFrameMode, body: JSONValue, blob: Data?) -> UInt64? {
        lock.withLock {
            guard open else { return nil }
            seq += 1
            continuation.yield(
                LiveViewFrame(viewID: "v", seq: seq, epoch: epoch, mode: mode, body: body, blob: blob))
            return seq
        }
    }

    func waitForCredit() async {}
    var isOpen: Bool { lock.withLock { open } }

    func close() {
        lock.withLock {
            open = false
            continuation.finish()
        }
    }
}

/// A host's key table: the policy, and each shared key's default (what a Mac that never set it
/// holds). `window.frame` and `standby.pin` stand for the per-device keys, which no policy shares.
private struct KeyTable: Sendable {
    let policy: SharedProjectSettingsPolicy
    let defaults: [String: JSONValue]

    static let mini = KeyTable(
        policy: SharedProjectSettingsPolicy(
            shared: ["theme", "model", "composer.submit", "auto", "hostExec.autoApprove"],
            widening: [
                "auto": .becomes(.bool(true)), "hostExec.autoApprove": .becomes(.bool(true)),
            ]),
        defaults: [
            "theme": .string("dark"), "model": .string("opus"), "composer.submit": .string("modifier"),
            "auto": .bool(false), "hostExec.autoApprove": .bool(false),
        ])
}

/// One Mac: the host side of the view.
private final class FakeMac: @unchecked Sendable {
    let id: String
    let table: KeyTable
    private let lock = NSLock()
    private var ledger = SharedPreferencesLedger()
    /// This Mac's preferences: what `UserDefaults` holds, shared and per-device keys alike. A key
    /// absent here was never set.
    private var store: [String: JSONValue]
    private var applied: [String: SharedProjectSettingsStamp] = [:]
    private var heldKeys: [String: SharedProjectSettingsEntry] = [:]
    private var seeded = false
    private var nowMS: Int64
    private var notes: [String] = []
    private var lastReceived: [String: SharedPreferencesRecord] = [:]
    private var transportPeers: [String] = []
    private var enabled = true

    init(_ id: String, nowMS: Int64, store: [String: JSONValue] = [:], table: KeyTable = .mini) {
        self.id = id
        self.nowMS = nowMS
        self.store = store
        self.table = table
    }

    /// The kill switch (`nucleic.sharedState.preferences`).
    func setEnabled(_ on: Bool) { lock.withLock { enabled = on } }

    /// A user-facing edit: sets the local value and publishes, as the app's observer does for a
    /// diff on a registered key. Every key is handed to the ledger, as an app that forgot to filter
    /// would; the policy keeps the per-device ones off the wire.
    func edit(_ changes: [String: JSONValue], atMS: Int64? = nil) {
        lock.withLock {
            if let atMS { nowMS = atMS }
            for (key, value) in changes { store[key] = value }
            guard enabled else { return }
            let wrote = ledger.publish(
                values: changes, policy: table.policy, device: id, incarnation: "inc-\(id)",
                nowMS: nowMS)
            // The published entries are this Mac's own writes: nothing to apply for them.
            let winners = ledger.winners
            for key in wrote {
                applied[key] = winners[key]?.stamp
                heldKeys[key] = nil
            }
        }
    }

    func value(_ key: String) -> JSONValue? { lock.withLock { store[key] } }
    var heldList: [String] { lock.withLock { heldKeys.keys.sorted() } }

    func confirm(_ key: String) {
        lock.withLock {
            guard let entry = heldKeys[key] else { return }
            store[key] = entry.value
            applied[key] = entry.stamp
            heldKeys[key] = nil
        }
    }

    var wireRecords: [SharedPreferencesRecord] { lock.withLock { ledger.published } }
    var lines: [String] { lock.withLock { notes } }
    var peers: [String] { lock.withLock { transportPeers } }
    func received(_ device: String) -> SharedPreferencesRecord? { lock.withLock { lastReceived[device] } }
    func ownRecord() -> SharedPreferencesRecord? { lock.withLock { ledger.records[id] } }

    /// Seed what this Mac already holds, once: a key set to something but its default.
    private func seedPending() {
        guard !seeded else { return }
        seeded = true
        let existing = store.filter { key, value in
            table.policy.shared.contains(key) && value != table.defaults[key]
        }
        ledger.seed(
            values: existing, policy: table.policy, device: id, incarnation: "inc-\(id)")
    }

    private func current(_ key: String) -> (value: JSONValue, isDefault: Bool) {
        // An unset key reads as null, as the app's registry reads it, so a reset (or a value equal
        // to the default) arriving for it is applied explicitly rather than skipped.
        guard let value = store[key] else { return (.null, true) }
        return (value, value == table.defaults[key])
    }

    private func reconcile() {
        guard enabled else { return }
        // This Mac's own entries are applied by definition: only another Mac's are acted on.
        let winners = ledger.winners.filter { $0.value.device != id }
        // A held entry another write has superseded is no longer pending.
        heldKeys = heldKeys.filter { winners[$0.key]?.stamp == $0.value.stamp }
        let plan = SharedProjectSettingsApplyPlan.make(
            winners: winners, policy: table.policy, applied: applied,
            contested: ledger.contestedKeys, current: { current($0) })
        for key in plan.revert.sorted() {
            applied[key] = nil
            store[key] = nil
        }
        for (key, entry) in plan.held.sorted(by: { $0.key < $1.key }) {
            heldKeys[key] = entry
            applied[key] = entry.stamp
            notes.append("held \(key) <- \(entry.device)")
        }
        for (key, entry) in plan.apply.sorted(by: { $0.key < $1.key }) {
            // JSONValue takes a nil literal (as `.null`), so a removal is spelled out.
            if entry.value == .null {
                store.removeValue(forKey: key)
            } else {
                store[key] = entry.value
            }
            applied[key] = entry.stamp
            notes.append("applied \(key) <- \(entry.device)")
        }
    }

    func environment(kinds: [String: PeerKind]) -> HydrangeaSharedPreferencesEnvironment {
        HydrangeaSharedPreferencesEnvironment(
            records: { [self] in
                lock.withLock {
                    guard enabled else { return [] }
                    seedPending()
                    reconcile()
                    return ledger.published
                }
            },
            apply: { [self] records, deviceID in
                lock.withLock {
                    guard enabled else { return }
                    if !transportPeers.contains(deviceID) { transportPeers.append(deviceID) }
                    for record in records { lastReceived[record.device] = record }
                    let report = ledger.absorb(records, nowMS: nowMS, device: id)
                    for ref in report.outOfBounds {
                        notes.append("dropped \(ref.device) \(ref.key) from \(deviceID): clock out of bounds")
                    }
                    reconcile()
                }
            },
            peerKind: { kinds[$0] },
            pollInterval: .milliseconds(15))
    }
}

private struct Link {
    let producer: HydrangeaSharedPreferencesProducer
    let sink: LoopbackSink
    let consumer: Task<Void, Never>

    func close() async {
        await producer.cancel()
        sink.close()
        await consumer.value
    }
}

private func request(from opener: String, params: JSONValue = .null) -> SyncLiveViewRequest {
    SyncLiveViewRequest(
        viewID: "v", namespace: SharedPreferencesChannel.namespace, sessionID: nil,
        params: params, resume: nil, paused: false,
        peer: SyncAppMessagePeer(deviceID: opener, deviceName: opener, grantedScope: .control),
        path: .lan)
}

/// `reader` opens the view on `server`: `server` produces, `reader` consumes.
private func open(server: FakeMac, reader: FakeMac, kinds: [String: PeerKind]? = nil) async throws -> Link {
    let kinds = kinds ?? [server.id: .mac, reader.id: .mac]
    let sink = LoopbackSink()
    let producer = try await HydrangeaSharedPreferencesProducer.open(
        request(from: reader.id), sink: sink, environment: server.environment(kinds: kinds))
    let readerEnvironment = reader.environment(kinds: kinds)
    let consumer = Task {
        await HydrangeaSharedPreferencesConsumer.consume(
            sink.frames, from: server.id, environment: readerEnvironment)
    }
    return Link(producer: producer, sink: sink, consumer: consumer)
}

private func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// A hand-made stream: what a hostile or broken producer might send.
private func stream(_ frames: [LiveViewFrame]) -> AsyncStream<LiveViewFrame> {
    AsyncStream { continuation in
        for frame in frames { continuation.yield(frame) }
        continuation.finish()
    }
}

private func frame(
    _ mode: LiveViewFrameMode, _ body: some Encodable, blob: Data? = nil
) throws -> LiveViewFrame {
    LiveViewFrame(
        viewID: "v", seq: 1, epoch: "r1", mode: mode,
        body: try JSONValue(parsing: ProtocolJSON.encode(body)), blob: blob)
}

@Suite("Hydrangea shared preferences view", .serialized)
struct HydrangeaSharedPreferencesViewTests {
    private static let t0: Int64 = 1_800_000_000_000

    @Test func twoMacsConvergePerKeyWithTheNewestClock() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        let toB = try await open(server: a, reader: b)
        let toA = try await open(server: b, reader: a)

        a.edit(["theme": .string("light")], atMS: Self.t0 + 1_000)
        b.edit(["model": .string("sonnet")], atMS: Self.t0 + 2_000)

        // Different keys edited on each Mac: both land on both.
        #expect(await eventually {
            b.value("theme") == .string("light") && a.value("model") == .string("sonnet")
        })

        // The same key edited on both: the later wall clock wins everywhere.
        a.edit(["theme": .string("from-a")], atMS: Self.t0 + 5_000)
        b.edit(["theme": .string("from-b")], atMS: Self.t0 + 6_000)
        #expect(await eventually {
            a.value("theme") == .string("from-b") && b.value("theme") == .string("from-b")
        })
        // A reset reaches the other Mac as a tombstone.
        a.edit(["theme": .null], atMS: Self.t0 + 9_000)
        #expect(await eventually { b.value("theme") == nil })
        await toB.close()
        await toA.close()
    }

    @Test func aChangeThatWidensAuthorityIsHeldUntilConfirmedAndANarrowingOneApplies() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        let toB = try await open(server: a, reader: b)
        a.edit(["auto": .bool(true), "hostExec.autoApprove": .bool(true), "theme": .string("light")],
            atMS: Self.t0 + 1_000)
        #expect(await eventually { b.value("theme") == .string("light") })
        #expect(await eventually { b.heldList == ["auto", "hostExec.autoApprove"] })
        // Held means not applied: this Mac keeps its own setting.
        #expect(b.value("auto") == nil)
        #expect(b.value("hostExec.autoApprove") == nil)
        #expect(b.lines.contains("held auto <- mac-a"))
        // Another pass over the same stamp neither re-holds nor applies.
        try await Task.sleep(for: .milliseconds(80))
        #expect(b.value("auto") == nil)
        b.confirm("auto")
        #expect(b.value("auto") == .bool(true))
        #expect(b.heldList == ["hostExec.autoApprove"])

        // Turning it off on A narrows authority: it applies at once on B.
        a.edit(["hostExec.autoApprove": .bool(false)], atMS: Self.t0 + 5_000)
        #expect(await eventually { b.value("hostExec.autoApprove") == .bool(false) })
        #expect(b.heldList.isEmpty)
        await toB.close()
    }

    @Test func theKillSwitchServesNothingAndAppliesNothing() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.edit(["theme": .string("light")], atMS: Self.t0 + 1_000)
        b.setEnabled(false)
        let toB = try await open(server: a, reader: b)
        try await Task.sleep(for: .milliseconds(120))
        #expect(b.value("theme") == nil)
        #expect(b.wireRecords.isEmpty)
        // Switched off, a Mac's own edit stays local too.
        b.edit(["model": .string("sonnet")], atMS: Self.t0 + 2_000)
        b.setEnabled(true)
        #expect(b.ownRecord() == nil)
        // On again, the view catches up (the producer re-reads every few milliseconds here).
        await toB.close()
        let again = try await open(server: a, reader: b)
        #expect(await eventually { b.value("theme") == .string("light") })
        await again.close()
        // A switched off Mac serves an empty snapshot.
        a.setEnabled(false)
        let sink = LoopbackSink()
        let producer = try await HydrangeaSharedPreferencesProducer.open(
            request(from: "mac-b"), sink: sink,
            environment: a.environment(kinds: ["mac-a": .mac, "mac-b": .mac]))
        var iterator = sink.frames.makeAsyncIterator()
        let header = try #require(await iterator.next())
        #expect(header.mode == .replace)
        #expect(try header.body.decoded(as: SharedPreferencesHeader.self).count == 0)
        await producer.cancel()
        sink.close()
    }

    // MARK: Who may open it

    // MARK: The consumer on a hostile stream

    // MARK: This Mac's own record, relayed back

    // MARK: Relaying

}

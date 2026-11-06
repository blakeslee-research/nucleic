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

private final class AppliedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int] = []
    func add(_ count: Int) { lock.withLock { storage.append(count) } }
    var counts: [Int] { lock.withLock { storage } }
}

/// A convergence host that implements only the shared preferences hooks.
private final class PreferencesOnlyDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let records: [SharedPreferencesRecord]
    private var deliveries: [String] = []

    init(records: [SharedPreferencesRecord]) { self.records = records }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] { [] }
    func sharedPreferencesRecords() async -> [SharedPreferencesRecord] { records }
    func applySharedPreferences(_ records: [SharedPreferencesRecord], from deviceID: String) async {
        lock.withLock { deliveries.append("\(records.map(\.device).joined(separator: ","))@\(deviceID)") }
    }

    var delivered: [String] { lock.withLock { deliveries } }
}

private func preferencesNode(convergence: (any HydrangeaConvergenceHostDelegate)?) -> HydrangeaNode {
    var delegates = HydrangeaNode.Delegates(
        host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil)
    delegates.convergence = convergence
    var dependencies = HydrangeaNodeServerDependencies.live(
        hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
    dependencies.ownerDeviceIDProvider = HydrangeaOwnerDeviceIDProvider()
    dependencies.ownerDeviceIDProvider.install("mac-self")
    return HydrangeaNode(
        uncheckedForTesting: HydrangeaNode.Configuration(
            hostName: "Shared Preferences Test", selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-shared-preferences-\(UUID().uuidString)"),
            profile: .headless),
        delegates: delegates, serverDependencies: dependencies)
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

    @Test func aTieOnTheClockGoesToTheDeviceID() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        // Both write in the same millisecond, before either hears of the other.
        a.edit(["theme": .string("from-a")], atMS: Self.t0 + 1_000)
        b.edit(["theme": .string("from-b")], atMS: Self.t0 + 1_000)
        let toB = try await open(server: a, reader: b)
        let toA = try await open(server: b, reader: a)
        // "mac-b" > "mac-a": B's write wins on both Macs.
        #expect(await eventually {
            a.value("theme") == .string("from-b") && b.value("theme") == .string("from-b")
        })
        await toB.close()
        await toA.close()
    }

    @Test func aWriteThatHasSeenAnotherBeatsItDespiteSkew() async throws {
        // B's wall clock runs a minute behind A's. B reads A's write, then edits: its clock still
        // orders after what it saw.
        let a = FakeMac("mac-a", nowMS: Self.t0 + 60_000)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.edit(["theme": .string("from-a")], atMS: Self.t0 + 60_000)
        let toB = try await open(server: a, reader: b)
        #expect(await eventually { b.value("theme") == .string("from-a") })
        b.edit(["theme": .string("from-b")], atMS: Self.t0 + 1_000)
        let toA = try await open(server: b, reader: a)
        #expect(await eventually { a.value("theme") == .string("from-b") })
        await toB.close()
        await toA.close()
    }

    @Test func aPerDeviceKeyNeverTravels() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0, store: ["window.frame": .string("0,0,800,600")])
        let b = FakeMac("mac-b", nowMS: Self.t0)
        let toB = try await open(server: a, reader: b)
        // The edit hands the ledger a shared key and two per-device ones; only the shared goes.
        a.edit([
            "theme": .string("light"), "window.frame": .string("10,10,900,700"),
            "standby.pin": .string("mac-z"),
        ], atMS: Self.t0 + 1_000)
        #expect(await eventually { b.value("theme") == .string("light") })
        #expect(a.ownRecord()?.values.keys.sorted() == ["theme"])
        #expect(b.received("mac-a")?.values.keys.sorted() == ["theme"])
        #expect(b.value("window.frame") == nil)
        #expect(b.value("standby.pin") == nil)
        // Nor does a per-device key a Mac already held enter at bootstrap.
        #expect(a.wireRecords.allSatisfy { !$0.values.keys.contains("window.frame") })
        await toB.close()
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

    @Test func aClockZeroValueFillsAKeyTheReceiverNeverSetAndNeverOverridesOne() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0, store: ["theme": .string("light"), "model": .string("sonnet")])
        let b = FakeMac("mac-b", nowMS: Self.t0, store: ["theme": .string("mono")])
        let toB = try await open(server: a, reader: b)
        let toA = try await open(server: b, reader: a)
        // B never set `model`: A's fills it. B set `theme` to something else: it keeps it, and so
        // does A, because neither value is stamped.
        #expect(await eventually { b.value("model") == .string("sonnet") })
        try await Task.sleep(for: .milliseconds(100))
        #expect(b.value("theme") == .string("mono"))
        #expect(a.value("theme") == .string("light"))
        // The first stamped edit settles it everywhere.
        a.edit(["theme": .string("dark-a")], atMS: Self.t0 + 1_000)
        #expect(await eventually { b.value("theme") == .string("dark-a") })
        await toB.close()
        await toA.close()
    }

    @Test func twoDifferentClockZeroValuesLeaveAThirdMacAtItsDefault() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0, store: ["theme": .string("light")])
        let b = FakeMac("mac-b", nowMS: Self.t0, store: ["theme": .string("mono")])
        let c = FakeMac("mac-c", nowMS: Self.t0)
        let toC1 = try await open(server: a, reader: c)
        // C takes A's clock-zero value while it is the only proposal...
        #expect(await eventually { c.value("theme") == .string("light") })
        // ...and puts it back to unset once B proposes a different one.
        let toC2 = try await open(server: b, reader: c)
        #expect(await eventually { c.value("theme") == nil })
        await toC1.close()
        await toC2.close()
    }

    @Test func aStampPastTheClockBoundNeverLandsOrMovesTheClock() async throws {
        let b = FakeMac("mac-b", nowMS: Self.t0)
        let day: Int64 = 86_400_000
        let record = SharedPreferencesRecord(
            device: "mac-evil",
            values: [
                "theme": SharedProjectSettingsEntry(
                    value: .string("future"), clock: SharedStateClock(ms: Self.t0 + 2 * day),
                    device: "mac-evil"),
                "composer.submit": SharedProjectSettingsEntry(
                    value: .string("x"), clock: SharedStateClock(ms: Self.t0, counter: 2_000_000),
                    device: "mac-evil"),
                "model": SharedProjectSettingsEntry(
                    value: .string("sonnet"), clock: SharedStateClock(ms: Self.t0 + 1_000),
                    device: "mac-evil"),
            ])
        let blob = try SharedPreferencesCodec.encodeRecords([record])
        await HydrangeaSharedPreferencesConsumer.consume(
            stream([
                try frame(.replace, SharedPreferencesCodec.header(for: [record])),
                try frame(.append, SharedPreferencesPage(offset: 0), blob: blob),
            ]),
            from: "mac-evil", environment: b.environment(kinds: [:]))
        #expect(b.value("model") == .string("sonnet"))
        #expect(b.value("theme") == nil)
        #expect(b.value("composer.submit") == nil)
        #expect(b.lines.contains("dropped mac-evil theme from mac-evil: clock out of bounds"))
        #expect(b.lines.contains("dropped mac-evil composer.submit from mac-evil: clock out of bounds"))
        // B's own next write orders after what it accepted, not after the far-future stamp.
        b.edit(["composer.submit": .string("enter")], atMS: Self.t0)
        let stamp = try #require(b.ownRecord()?.values["composer.submit"])
        #expect(stamp.clock == SharedStateClock(ms: Self.t0 + 1_000, counter: 1))
    }

    @Test func aThirdMacLearnsAWriteItsWriterNeverSentIt() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        let c = FakeMac("mac-c", nowMS: Self.t0)
        a.edit(["theme": .string("light")], atMS: Self.t0 + 1_000)
        // A reaches B; C only ever talks to B, which relays A's record under A's stamps.
        let toB = try await open(server: a, reader: b)
        #expect(await eventually { b.value("theme") == .string("light") })
        let toC = try await open(server: b, reader: c)
        #expect(await eventually { c.value("theme") == .string("light") })
        #expect(c.received("mac-a")?.values["theme"]?.device == "mac-a")
        await toB.close()
        await toC.close()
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

    @Test func aChangeAfterTheViewIsOpenReachesThePeerWithoutAReopen() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        let toB = try await open(server: a, reader: b)
        try await Task.sleep(for: .milliseconds(60))
        a.edit(["model": .string("haiku")], atMS: Self.t0 + 3_000)
        #expect(await eventually { b.value("model") == .string("haiku") })
        #expect(b.peers == ["mac-a"])
        await toB.close()
    }

    @Test func aResyncStartsTheSnapshotOver() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        a.edit(["theme": .string("light")], atMS: Self.t0 + 1_000)
        let sink = LoopbackSink()
        let producer = try await HydrangeaSharedPreferencesProducer.open(
            request(from: "mac-b"), sink: sink,
            environment: a.environment(kinds: ["mac-a": .mac, "mac-b": .mac]))
        var iterator = sink.frames.makeAsyncIterator()
        #expect(await iterator.next()?.mode == .replace)
        #expect(await iterator.next()?.mode == .append)
        await producer.resync()
        let again = await iterator.next()
        #expect(again?.mode == .replace)
        #expect(again?.epoch == "r2")
        await producer.cancel()
        sink.close()
    }

    // MARK: Who may open it

    @Test func onlyAPairedMacMayOpenIt() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        for kind in [PeerKind.iphone, PeerKind.cloud] {
            let environment = a.environment(kinds: ["peer": kind])
            await #expect(throws: LiveViewTerminated(reason: .forbidden)) {
                _ = try await HydrangeaSharedPreferencesProducer.open(
                    request(from: "peer"), sink: LoopbackSink(), environment: environment)
            }
        }
        let unpaired = a.environment(kinds: [:])
        await #expect(throws: LiveViewTerminated(reason: .forbidden)) {
            _ = try await HydrangeaSharedPreferencesProducer.open(
                request(from: "stranger"), sink: LoopbackSink(), environment: unpaired)
        }
    }

    @Test func aBadOrNewerChannelVersionIsRefused() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let environment = a.environment(kinds: ["peer": .mac])
        await #expect(throws: LiveViewTerminated(reason: .error)) {
            _ = try await HydrangeaSharedPreferencesProducer.open(
                request(from: "peer", params: .string("nope")), sink: LoopbackSink(),
                environment: environment)
        }
        await #expect(throws: LiveViewTerminated(reason: .unsupported)) {
            _ = try await HydrangeaSharedPreferencesProducer.open(
                request(from: "peer", params: .object(["channelVersion": .number(2)])),
                sink: LoopbackSink(), environment: environment)
        }
    }

    /// The node builds the view's environment from its convergence delegate: the host's records
    /// are what it serves, and every page reaches the host with the peer the view is open on. A
    /// node without the delegate neither serves nor consumes the view.
    @Test func theNodeHandsTheHostThePeerTheViewIsOpenOn() async throws {
        let mine = SharedPreferencesRecord(device: "mac-self")
        let delegate = PreferencesOnlyDelegate(records: [mine])
        let node = preferencesNode(convergence: delegate)
        let environment = try #require(await node.sharedPreferencesEnvironment())
        #expect(await environment.records() == [mine])
        let relayed = SharedPreferencesRecord(
            device: "mac-writer",
            values: ["theme": SharedProjectSettingsEntry(
                value: .string("light"), clock: SharedStateClock(ms: Self.t0), device: "mac-writer")])
        await HydrangeaSharedPreferencesConsumer.consume(
            stream([
                try frame(.replace, SharedPreferencesCodec.header(for: [relayed])),
                try frame(
                    .append, SharedPreferencesPage(offset: 0),
                    blob: SharedPreferencesCodec.encodeRecords([relayed])),
            ]),
            from: "mac-relay", environment: environment)
        #expect(delegate.delivered == ["mac-writer@mac-relay"])
        await #expect(throws: LiveViewTerminated(reason: .forbidden)) {
            _ = try await HydrangeaSharedPreferencesProducer.open(
                request(from: "mac-relay"), sink: LoopbackSink(), environment: environment)
        }
        let bare = preferencesNode(convergence: nil)
        #expect(await bare.sharedPreferencesEnvironment() == nil)
        withExtendedLifetime(node) {}
    }

    // MARK: The consumer on a hostile stream

    @Test func aCutOrOutOfOrderStreamNeverHalfApplies() async throws {
        let applied = AppliedBox()
        var environment = FakeMac("mac-a", nowMS: Self.t0).environment(kinds: [:])
        environment.apply = { records, _ in applied.add(records.count) }
        let record = SharedPreferencesRecord(
            device: "mac-b",
            values: ["theme": SharedProjectSettingsEntry(
                value: .string("x"), clock: SharedStateClock(ms: Self.t0), device: "mac-b")])
        let blob = try SharedPreferencesCodec.encodeRecords([record])
        let frames = try [
            // An append before any header.
            frame(.append, SharedPreferencesPage(offset: 0), blob: blob),
            // A header, then a page at the wrong offset, then one that overruns the count.
            frame(.replace, SharedPreferencesHeader(count: 1, digest: "d")),
            frame(.append, SharedPreferencesPage(offset: 5), blob: blob),
            frame(
                .append, SharedPreferencesPage(offset: 0),
                blob: try SharedPreferencesCodec.encodeRecords([record, record])),
            // The good page.
            frame(.append, SharedPreferencesPage(offset: 0), blob: blob),
            // A blob that is not an array at all.
            frame(.replace, SharedPreferencesHeader(count: 1, digest: "d")),
            frame(.append, SharedPreferencesPage(offset: 0), blob: Data("{}".utf8)),
        ]
        await HydrangeaSharedPreferencesConsumer.consume(
            stream(frames), from: "mac-b", environment: environment)
        #expect(applied.counts == [1])
    }

    /// One record this build cannot read must not strand the rest of the snapshot: pages are
    /// counted by their raw length.
    @Test func aPageWithAnUnreadableRecordStillAdvancesTheOffset() async throws {
        let applied = AppliedBox()
        var environment = FakeMac("mac-a", nowMS: Self.t0).environment(kinds: [:])
        environment.apply = { records, _ in applied.add(records.count) }
        func record(_ device: String) -> SharedPreferencesRecord {
            SharedPreferencesRecord(
                device: device,
                values: ["theme": SharedProjectSettingsEntry(
                    value: .string(device), clock: SharedStateClock(ms: Self.t0), device: device)])
        }
        let good = try SharedPreferencesCodec.encodeRecords([record("mac-b")])
        // [unreadable, good] on page one, [good] on page two.
        let first = Data(#"[{"v":1},"#.utf8) + good.dropFirst()
        let frames = try [
            frame(.replace, SharedPreferencesHeader(count: 3, digest: "d")),
            frame(.append, SharedPreferencesPage(offset: 0), blob: first),
            frame(
                .append, SharedPreferencesPage(offset: 2),
                blob: SharedPreferencesCodec.encodeRecords([record("mac-c")])),
        ]
        await HydrangeaSharedPreferencesConsumer.consume(
            stream(frames), from: "mac-b", environment: environment)
        #expect(applied.counts == [1, 1])
    }

    @Test func aSnapshotPastTheRecordBoundIsAppliedUpToTheBound() async throws {
        let applied = AppliedBox()
        var environment = FakeMac("mac-a", nowMS: Self.t0).environment(kinds: [:])
        environment.apply = { records, _ in applied.add(records.count) }
        let bound = SharedPreferencesChannel.maxRecords
        let records = (0..<(bound + 8)).map {
            SharedPreferencesRecord(
                device: String(format: "mac-%03d", $0),
                values: ["theme": SharedProjectSettingsEntry(
                    value: .string("x"), clock: SharedStateClock(ms: Self.t0), device: "d")])
        }
        var frames = [try frame(.replace, SharedPreferencesHeader(count: records.count, digest: "d"))]
        var offset = 0
        while offset < records.count {
            let chunk = Array(records[offset..<min(offset + 16, records.count)])
            frames.append(
                try frame(
                    .append, SharedPreferencesPage(offset: offset),
                    blob: SharedPreferencesCodec.encodeRecords(chunk)))
            offset += chunk.count
        }
        await HydrangeaSharedPreferencesConsumer.consume(
            stream(frames), from: "mac-b", environment: environment)
        #expect(applied.counts.reduce(0, +) == bound)
    }

    // MARK: This Mac's own record, relayed back

    /// A Mac that lost its shared state but kept its device ID (a reset, an unreadable state file,
    /// a reinstall keeping the Keychain identity) starts a new incarnation, and its earlier
    /// install's writes come back to it relayed under its own device ID. They are folded by the
    /// usual rule rather than dropped, and their clocks observed, so the Mac converges with what
    /// the others hold of it and its next write orders after them.
    @Test func anEarlierInstallsWritesComingBackAreFoldedAndTheirClocksObserved() throws {
        let policy = KeyTable.mini.policy
        // The earlier install wrote two keys, a minute ahead of the new install's wall clock.
        var earlier = SharedPreferencesLedger()
        earlier.publish(
            values: ["theme": .string("light"), "model": .string("opus")], policy: policy,
            device: "mac-a", incarnation: "inc-old", nowMS: Self.t0 + 60_000)
        let relayed = try #require(earlier.records["mac-a"])
        let newest = try #require(relayed.values.values.map(\.clock).max())
        // The new install seeded what it holds, at clock zero.
        var ledger = SharedPreferencesLedger()
        ledger.seed(
            values: ["model": .string("sonnet"), "composer.submit": .string("enter")],
            policy: policy, device: "mac-a", incarnation: "inc-new")
        let report = ledger.absorb(
            [relayed], nowMS: Self.t0, device: "mac-a", incarnation: "inc-new")
        #expect(report.own == 1)
        #expect(report.changed == ["mac-a"])
        let own = try #require(ledger.records["mac-a"])
        // A stamped write fills the key the new install never held and replaces its clock-zero
        // seed; the seed of a key the earlier install never wrote stays.
        #expect(own.values["theme"]?.incarnation == "inc-old")
        #expect(own.values["model"]?.value == .string("opus"))
        #expect(own.values["composer.submit"]?.value == .string("enter"))
        #expect(own.values["composer.submit"]?.incarnation == "inc-new")
        // Not this install's writes: the host applies them like another Mac's.
        #expect(ledger.winners["theme"]?.incarnation == "inc-old")
        #expect(ledger.clock.last == newest)
        // The next edit orders after them, though the wall clock runs a minute behind.
        ledger.publish(
            values: ["theme": .string("dark")], policy: policy, device: "mac-a",
            incarnation: "inc-new", nowMS: Self.t0)
        let edit = try #require(ledger.records["mac-a"]?.values["theme"])
        #expect(edit.clock > newest)
        #expect(edit.incarnation == "inc-new")
        // A copy of this install's own writes coming back, stale or trimmed by a relay, changes
        // nothing; its clock is still observed.
        var stale = try #require(ledger.records["mac-a"])
        let later = SharedStateClock(ms: Self.t0 + 120_000)
        stale.values["theme"] = SharedProjectSettingsEntry(
            value: .string("stale"), clock: later, device: "mac-a", incarnation: "inc-new")
        stale.values["composer.submit"] = nil
        let before = ledger.records["mac-a"]
        let again = ledger.absorb([stale], nowMS: Self.t0, device: "mac-a", incarnation: "inc-new")
        #expect(again.changed.isEmpty)
        #expect(again.own == 1)
        #expect(ledger.records["mac-a"] == before)
        #expect(ledger.clock.last == later)
        // Without an incarnation the whole record is left out, its clocks still observed.
        var legacy = SharedPreferencesLedger()
        #expect(legacy.absorb([relayed], nowMS: Self.t0, device: "mac-a").changed.isEmpty)
        #expect(legacy.records["mac-a"] == nil)
        #expect(legacy.clock.last == newest)
    }

    // MARK: Relaying

    /// A record a Mac trimmed on receipt (an entry past a bound left out) and relays onward under
    /// the writer's stamps: what it carries applies everywhere, and what it lacks is only missing,
    /// never a reset, on a third Mac or back on the writer.
    @Test func aTrimmedRecordRelaysSafely() async throws {
        let long = String(repeating: "x", count: SharedPreferencesChannel.maxStringValueBytes + 1)
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        let c = FakeMac("mac-c", nowMS: Self.t0)
        // C set its own model earlier; A's over-long one must neither replace nor clear it.
        c.edit(["model": .string("haiku")], atMS: Self.t0 + 500)
        a.edit(["theme": .string("light"), "model": .string(long)], atMS: Self.t0 + 1_000)
        let toB = try await open(server: a, reader: b)
        #expect(await eventually { b.value("theme") == .string("light") })
        // B kept what it could read: A's record without the over-long entry.
        #expect(b.received("mac-a")?.values.keys.sorted() == ["theme"])
        #expect(b.value("model") == nil)
        // C hears A only through B: the trimmed copy, under A's own stamp.
        let toC = try await open(server: b, reader: c)
        #expect(await eventually { c.value("theme") == .string("light") })
        let relayed = try #require(c.received("mac-a"))
        #expect(relayed.values.keys.sorted() == ["theme"])
        #expect(relayed.values["theme"] == a.ownRecord()?.values["theme"])
        #expect(c.value("model") == .string("haiku"))
        // Back on A, the trimmed copy of its own record changes nothing.
        let toA = try await open(server: b, reader: a)
        #expect(await eventually { a.peers == ["mac-b"] })
        try await Task.sleep(for: .milliseconds(60))
        #expect(a.ownRecord()?.values.keys.sorted() == ["model", "theme"])
        #expect(a.value("model") == .string(long))
        // A later write within the bounds reaches C through the same relay.
        a.edit(["model": .string("sonnet")], atMS: Self.t0 + 2_000)
        #expect(await eventually { c.value("model") == .string("sonnet") })
        await toB.close()
        await toC.close()
        await toA.close()
    }
}

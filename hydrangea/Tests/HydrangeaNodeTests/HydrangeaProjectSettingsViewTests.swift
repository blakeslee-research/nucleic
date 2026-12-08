import Foundation
import Testing
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

// Track S, S3: the `org.hydrangea.project.settings` view over a loopback. Each fake Mac is a small
// host in the shape of the app side (`AppStore+SharedProjectSettings`): a ledger, a field table,
// registered projects with their local values, seeding when a project registers or the records
// are read, publishing on an edit, and an apply step driven by the SDK's own apply plan. A
// producer serves one Mac's records into a loopback sink, and the other Mac's consumer folds the
// frames in.

/// A sink that turns what a producer emits into the frames a client would pull.
private final class LoopbackSink: HydrangeaProjectSettingsFrameSink, @unchecked Sendable {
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

/// A host's field table: the policy, and each field's default (what a new project holds).
private struct FieldTable: Sendable {
    let policy: SharedProjectSettingsPolicy
    let defaults: [String: JSONValue]

    /// The app's table in miniature: `defaultBranch`, two sandbox fields that each widen agent
    /// authority one way, an executable field, and a plain number.
    static let mini = FieldTable(
        policy: SharedProjectSettingsPolicy(
            shared: ["defaultBranch", "sandbox.enabled", "sandbox.image", "exec.setup", "idle.seconds"],
            executable: ["exec.setup"],
            widening: ["sandbox.enabled": .leaves(.bool(true)), "sandbox.image": .set]),
        defaults: [
            "defaultBranch": .string("main"), "sandbox.enabled": .bool(false), "sandbox.image": .null,
            "exec.setup": .null, "idle.seconds": .number(600),
        ])

    /// The app's fifteen shared fields (`SharedProjectSettingsFields`) with their defaults, rules
    /// and JSON shapes. Names carrying the app's product words are swapped for neutral stand-ins,
    /// as the SDK purity gate requires: `ship.target` is the autoship branch, and `trunk.*` the
    /// shared-trunk mode's four fields.
    static let app = FieldTable(
        policy: SharedProjectSettingsPolicy(
            shared: Set(appDefaults.keys),
            executable: ["setupScript", "trunk.prelandHook"],
            widening: [
                "sandbox.enabled": .leaves(.bool(true)), "sandbox.image": .set,
                "ship.target": .set, "suppressPushPRPrompt": .becomes(.bool(true)),
            ]),
        defaults: appDefaults)

    static let appDefaults: [String: JSONValue] = [
        "defaultBranch": .string("main"),
        "ship.target": .null,
        "suppressPushPRPrompt": .bool(false),
        "defaultBackend": .string("claudeCode"),
        "sandbox.enabled": .bool(false),
        "sandbox.image": .null,
        "sandbox.idleTimeoutSeconds": .number(900),
        "sandbox.sshOverCloudflared": .bool(false),
        "trunk.enabled": .bool(false),
        "trunk.branch": .string("shared/trunk"),
        "trunk.prelandHook": .null,
        "trunk.keepWarmIdleSeconds": .number(4),
        "setupPolicy": .string("block"),
        "setupScript": .null,
        "mcp.overrides": .array([]),
    ]
}

/// One Mac: the host side of the view.
private final class FakeMac: @unchecked Sendable {
    struct LocalProject {
        var identity: SharedProjectIdentity
        var values: [String: JSONValue]
        /// Fields that only this Mac has (`worktreeBase`, host-exec consent, ...).
        var localOnly: [String: JSONValue]
        var applied: [String: SharedProjectSettingsStamp] = [:]
        var seeded = false
    }

    let id: String
    let table: FieldTable
    private let lock = NSLock()
    private var ledger = SharedProjectSettingsLedger()
    private var projects: [String: LocalProject] = [:]
    private var heldFields: [String: [String: SharedProjectSettingsEntry]] = [:]
    private var nowMS: Int64
    private var notes: [String] = []
    private var applies: [String] = []
    private var lastReceived: [String: SharedProjectSettingsRecord] = [:]
    private var transportPeers: [String] = []

    init(_ id: String, nowMS: Int64, table: FieldTable = .mini) {
        self.id = id
        self.nowMS = nowMS
        self.table = table
    }

    /// Register a repo with the values it already holds here (the rest at their defaults), and
    /// seed it as the app does.
    func register(
        _ name: String, identity: SharedProjectIdentity, values: [String: JSONValue] = [:],
        localOnly: [String: JSONValue] = [:]
    ) {
        lock.withLock {
            projects[name] = LocalProject(
                identity: identity, values: table.defaults.merging(values) { _, new in new },
                localOnly: localOnly)
            seedPending()
            reconcile()
        }
    }

    /// A user-facing edit: sets local values and publishes, as `noteSharedProjectSettingsEdit`
    /// does. The local-only values are handed to the ledger too, as an app that forgot to filter
    /// would; the policy keeps them off the wire.
    func edit(_ name: String, _ changes: [String: JSONValue], atMS: Int64? = nil) {
        lock.withLock {
            guard var project = projects[name] else { return }
            if let atMS { nowMS = atMS }
            for (field, value) in changes { project.values[field] = value }
            projects[name] = project
            guard ledger.key(for: project.identity) != nil else {
                noteConflict(name, project.identity)
                return
            }
            let wrote = ledger.publish(
                identity: project.identity, values: changes.merging(project.localOnly) { a, _ in a },
                policy: table.policy, device: id, incarnation: "inc-\(id)", nowMS: nowMS)
            // The published entries are this Mac's own writes: nothing to apply for them.
            let winners = ledger.winners(for: project.identity).fields
            for field in wrote {
                projects[name]?.applied[field] = winners[field]?.stamp
                heldFields[name]?[field] = nil
            }
        }
    }

    func value(_ name: String, _ field: String) -> JSONValue? {
        lock.withLock { projects[name]?.values[field] }
    }

    func held(_ name: String) -> [String] {
        lock.withLock { (heldFields[name] ?? [:]).keys.sorted() }
    }

    func confirm(_ name: String, field: String) {
        lock.withLock {
            guard let entry = heldFields[name]?[field] else { return }
            projects[name]?.values[field] = entry.value
            projects[name]?.applied[field] = entry.stamp
            heldFields[name]?[field] = nil
        }
    }

    var wireRecords: [SharedProjectSettingsRecord] { lock.withLock { ledger.published } }
    var lines: [String] { lock.withLock { notes } }
    var appliedLog: [String] { lock.withLock { applies } }
    /// The peers pages arrived from, as the consumer named them.
    var peers: [String] { lock.withLock { transportPeers } }
    /// The last record a peer sent under `key`, whether or not it was folded.
    func received(_ key: String) -> SharedProjectSettingsRecord? { lock.withLock { lastReceived[key] } }
    /// This Mac's own record for a registered project.
    func ownRecord(_ name: String) -> SharedProjectSettingsRecord? {
        lock.withLock {
            guard let identity = projects[name]?.identity, let key = ledger.key(for: identity) else {
                return nil
            }
            return ledger.records[key]
        }
    }

    private func noteConflict(_ name: String, _ identity: SharedProjectIdentity) {
        let line = "identity-conflict \(name) \(ledger.conflictingKeys(for: identity).joined(separator: ","))"
        if !notes.contains(line) { notes.append(line) }
    }

    /// Pre-existing values enter at clock zero once per project: every field off its default, and
    /// `defaultBranch` always (`SharedProjectSettingsFields.seedValues`). A repo whose key another
    /// repo holds seeds nothing, and is tried again later.
    private func seedPending() {
        for (name, project) in projects.sorted(by: { $0.key < $1.key }) where !project.seeded {
            guard ledger.key(for: project.identity) != nil else {
                noteConflict(name, project.identity)
                continue
            }
            let values = project.values.filter { field, value in
                field == "defaultBranch" || value != table.defaults[field]
            }
            ledger.seed(
                identity: project.identity, values: values, policy: table.policy, device: id,
                incarnation: "inc-\(id)")
            projects[name]?.seeded = true
        }
    }

    /// Apply the winners to every registered project (dormant for the rest).
    private func reconcile() {
        for (name, project) in projects.sorted(by: { $0.key < $1.key }) {
            let winners = ledger.winners(for: project.identity).fields
            // A held entry another write has superseded is no longer pending.
            heldFields[name] = heldFields[name]?.filter { winners[$0.key]?.stamp == $0.value.stamp }
            let defaults = table.defaults
            let plan = SharedProjectSettingsApplyPlan.make(
                winners: winners, policy: table.policy, applied: project.applied,
                contested: ledger.contestedFields(for: project.identity),
                current: { field in
                    let value = project.values[field] ?? .null
                    // `defaultBranch` has no default: a repo always has one.
                    return (value, field != "defaultBranch" && value == defaults[field])
                })
            for field in plan.revert.sorted() {
                projects[name]?.applied[field] = nil
                guard project.values[field] != defaults[field] else { continue }
                projects[name]?.values[field] = defaults[field]
                applies.append("\(name).\(field) reverted")
            }
            for (field, entry) in plan.apply.sorted(by: { $0.key < $1.key }) {
                projects[name]?.values[field] = entry.value
                projects[name]?.applied[field] = entry.stamp
                applies.append("\(name).\(field) <- \(entry.device)")
            }
            for (field, entry) in plan.held {
                heldFields[name, default: [:]][field] = entry
                projects[name]?.applied[field] = entry.stamp
            }
        }
    }

    func environment(
        kinds: [String: PeerKind],
        sharesState: @escaping @Sendable (String) -> Bool? = { _ in true }
    ) -> HydrangeaProjectSettingsEnvironment {
        HydrangeaProjectSettingsEnvironment(
            records: { [self] in
                lock.withLock {
                    seedPending()
                    reconcile()
                    return ledger.published
                }
            },
            apply: { [self] records, deviceID in
                lock.withLock {
                    if !transportPeers.contains(deviceID) { transportPeers.append(deviceID) }
                    for record in records { lastReceived[record.key] = record }
                    let report = ledger.absorb(records, nowMS: nowMS, device: id)
                    for key in report.conflicting {
                        let line = "skipped \(key) from \(deviceID): identity-conflict"
                        if !notes.contains(line) { notes.append(line) }
                    }
                    for ref in report.outOfBounds {
                        notes.append("dropped \(ref.key) \(ref.field) from \(deviceID): clock out of bounds")
                    }
                    reconcile()
                }
            },
            peerKind: { kinds[$0] },
            pollInterval: .milliseconds(15),
            peerSharesState: { sharesState($0) })
    }
}

private struct Link {
    let producer: HydrangeaProjectSettingsProducer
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
        viewID: "v", namespace: SharedProjectSettingsChannel.namespace, sessionID: nil,
        params: params, resume: nil, paused: false,
        peer: SyncAppMessagePeer(deviceID: opener, deviceName: opener, grantedScope: .control),
        path: .lan)
}

/// `reader` opens the view on `server`: `server` produces, `reader` consumes.
private func open(server: FakeMac, reader: FakeMac, kinds: [String: PeerKind]? = nil) async throws -> Link {
    let kinds = kinds ?? [server.id: .mac, reader.id: .mac]
    let sink = LoopbackSink()
    let producer = try await HydrangeaProjectSettingsProducer.open(
        request(from: reader.id), sink: sink, environment: server.environment(kinds: kinds))
    let readerEnvironment = reader.environment(kinds: kinds)
    let consumer = Task {
        await HydrangeaProjectSettingsConsumer.consume(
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

@Suite("Hydrangea project settings view", .serialized)
struct HydrangeaProjectSettingsViewTests {
    private static let t0: Int64 = 1_800_000_000_000
    private static let repo = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/p")
    /// The same repo as another Mac sees it: a different clone path, no origin.
    private static let repoNoOrigin = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: nil)
    /// A fork of `repo`: the same root commit, its own remote.
    private static let fork = SharedProjectIdentity(rootCommitSHA: "r1", normalizedRemote: "h/fork")

    @Test func twoMacsConvergePerFieldWithTheNewestClock() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        b.register("p", identity: Self.repoNoOrigin)
        let toB = try await open(server: a, reader: b)
        let toA = try await open(server: b, reader: a)

        a.edit("p", ["defaultBranch": .string("develop")], atMS: Self.t0 + 1_000)
        b.edit("p", ["sandbox.enabled": .bool(true)], atMS: Self.t0 + 2_000)

        // Different fields edited on each Mac: both land on both.
        #expect(await eventually {
            b.value("p", "defaultBranch") == .string("develop")
                && a.value("p", "sandbox.enabled") == .bool(true)
        })

        // The same field edited on both: the later wall clock wins everywhere.
        a.edit("p", ["defaultBranch": .string("from-a")], atMS: Self.t0 + 5_000)
        b.edit("p", ["defaultBranch": .string("from-b")], atMS: Self.t0 + 6_000)
        #expect(await eventually {
            a.value("p", "defaultBranch") == .string("from-b")
                && b.value("p", "defaultBranch") == .string("from-b")
        })
        await toB.close()
        await toA.close()
    }

    // MARK: A fork and its upstream

    /// The same pair on two Macs, in every order the records can meet: both registered first;
    /// the fork registered after the upstream's record arrived; the upstream registered after the
    /// fork's record arrived.
    @Test func aForkAndItsUpstreamOnTwoMacsNeverApplyEachOthersSettings() async throws {
        // Both registered before the Macs meet: each owns its key and skips the other's record.
        do {
            let a = FakeMac("mac-a", nowMS: Self.t0)
            let b = FakeMac("mac-b", nowMS: Self.t0)
            a.register("up", identity: Self.repo)
            b.register("fork", identity: Self.fork)
            let toB = try await open(server: a, reader: b)
            let toA = try await open(server: b, reader: a)
            a.edit("up", ["sandbox.enabled": .bool(true), "idle.seconds": .number(900)], atMS: Self.t0 + 1_000)
            b.edit("fork", ["defaultBranch": .string("fork-main"), "idle.seconds": .number(1200)], atMS: Self.t0 + 2_000)
            #expect(await eventually {
                b.received("project.r1")?.fields["idle.seconds"]?.value == .number(900)
                    && a.received("project.r1")?.fields["idle.seconds"]?.value == .number(1200)
            })
            #expect(b.value("fork", "sandbox.enabled") == .bool(false))
            #expect(b.value("fork", "idle.seconds") == .number(1200))
            #expect(a.value("up", "idle.seconds") == .number(900))
            #expect(a.value("up", "defaultBranch") == .string("main"))
            #expect(a.ownRecord("up")?.identity == Self.repo)
            #expect(b.ownRecord("fork")?.identity == Self.fork)
            #expect(a.lines.contains("skipped project.r1 from mac-b: identity-conflict"))
            #expect(b.lines.contains("skipped project.r1 from mac-a: identity-conflict"))
            await toB.close()
            await toA.close()
        }
        // One Mac holds the other's record, dormant, before its own repo registers: the
        // newcomer's key is taken, so it shares nothing and takes nothing.
        for upstreamArrivesFirst in [true, false] {
            let a = FakeMac("mac-a", nowMS: Self.t0)
            let b = FakeMac("mac-b", nowMS: Self.t0)
            let (present, presentName, presentIdentity) =
                upstreamArrivesFirst ? (a, "up", Self.repo) : (a, "fork", Self.fork)
            let (late, lateName, lateIdentity) =
                upstreamArrivesFirst ? (b, "fork", Self.fork) : (b, "up", Self.repo)
            present.register(presentName, identity: presentIdentity)
            present.edit(presentName, ["sandbox.enabled": .bool(true)], atMS: Self.t0 + 1_000)
            let toLate = try await open(server: present, reader: late)
            let toPresent = try await open(server: late, reader: present)
            #expect(await eventually { late.wireRecords.map(\.key) == ["project.r1"] })

            late.register(lateName, identity: lateIdentity)
            #expect(late.lines.contains("identity-conflict \(lateName) project.r1"))
            #expect(late.value(lateName, "sandbox.enabled") == .bool(false))
            #expect(late.ownRecord(lateName) == nil)

            // Its own edit is not published, so the other Mac never sees it.
            late.edit(lateName, ["idle.seconds": .number(1200)], atMS: Self.t0 + 2_000)
            #expect(late.wireRecords.count == 1)
            #expect(late.wireRecords[0].fields["idle.seconds"] == nil)

            // A later edit on the other Mac still does not reach it.
            present.edit(presentName, ["idle.seconds": .number(900)], atMS: Self.t0 + 3_000)
            #expect(await eventually {
                late.received("project.r1")?.fields["idle.seconds"]?.value == .number(900)
            })
            #expect(late.value(lateName, "idle.seconds") == .number(1200))
            #expect(late.value(lateName, "sandbox.enabled") == .bool(false))
            #expect(present.value(presentName, "idle.seconds") == .number(900))
            await toLate.close()
            await toPresent.close()
        }
    }

    @Test func anExecutableEntryIsHeldUntilConfirmedOnThisMac() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        b.register("p", identity: Self.repo)
        let toB = try await open(server: a, reader: b)
        a.edit(
            "p", ["exec.setup": .string("make setup"), "defaultBranch": .string("develop")],
            atMS: Self.t0 + 1_000)
        #expect(await eventually { b.value("p", "defaultBranch") == .string("develop") })
        // The script travelled, and waits.
        #expect(await eventually { b.held("p") == ["exec.setup"] })
        #expect(b.value("p", "exec.setup") == .null)
        b.confirm("p", field: "exec.setup")
        #expect(b.value("p", "exec.setup") == .string("make setup"))
        #expect(b.held("p").isEmpty)

        // A changed script is held again, keyed by its stamp.
        a.edit("p", ["exec.setup": .string("make other")], atMS: Self.t0 + 9_000)
        #expect(await eventually { b.held("p") == ["exec.setup"] })
        #expect(b.value("p", "exec.setup") == .string("make setup"))
        await toB.close()
    }

    @Test func aChangeThatWidensAuthorityIsHeldAndANarrowingOneApplies() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        b.register("p", identity: Self.repo)
        let toB = try await open(server: a, reader: b)
        // Turning the sandbox on narrows: it applies at once.
        a.edit("p", ["sandbox.enabled": .bool(true)], atMS: Self.t0 + 1_000)
        #expect(await eventually { b.value("p", "sandbox.enabled") == .bool(true) })
        // Turning it off would move agents onto the host: held.
        a.edit("p", ["sandbox.enabled": .bool(false)], atMS: Self.t0 + 2_000)
        #expect(await eventually { b.held("p") == ["sandbox.enabled"] })
        #expect(b.value("p", "sandbox.enabled") == .bool(true))
        // An image is something this Mac would pull and run: held. Clearing it narrows.
        a.edit("p", ["sandbox.image": .string("registry.example/agent:9")], atMS: Self.t0 + 3_000)
        #expect(await eventually { b.held("p") == ["sandbox.enabled", "sandbox.image"] })
        #expect(b.value("p", "sandbox.image") == .null)
        b.confirm("p", field: "sandbox.image")
        #expect(b.value("p", "sandbox.image") == .string("registry.example/agent:9"))
        a.edit("p", ["sandbox.image": .null], atMS: Self.t0 + 4_000)
        #expect(await eventually { b.value("p", "sandbox.image") == .null })
        // A later write supersedes the held one: turned back on, nothing is pending.
        a.edit("p", ["sandbox.enabled": .bool(true)], atMS: Self.t0 + 5_000)
        #expect(await eventually { b.held("p").isEmpty })
        #expect(b.value("p", "sandbox.enabled") == .bool(true))
        await toB.close()
    }

    // MARK: Bootstrap

    // MARK: Clock bounds

    /// A peer whose clock is days ahead, or whose counter is absurd, neither lands a value nor
    /// drags this Mac's clock along: its next write is stamped from what it accepted.
    @Test func aStampPastTheClockBoundNeverLandsOrMovesTheClock() async throws {
        let b = FakeMac("mac-b", nowMS: Self.t0)
        b.register("p", identity: Self.repo)
        let day: Int64 = 86_400_000
        let record = SharedProjectSettingsRecord(
            key: "project.r1", identity: Self.repo,
            fields: [
                "defaultBranch": SharedProjectSettingsEntry(
                    value: .string("future"), clock: SharedStateClock(ms: Self.t0 + 2 * day),
                    device: "mac-evil"),
                "idle.seconds": SharedProjectSettingsEntry(
                    value: .number(1), clock: SharedStateClock(ms: Self.t0, counter: 2_000_000),
                    device: "mac-evil"),
                "sandbox.enabled": SharedProjectSettingsEntry(
                    value: .bool(true), clock: SharedStateClock(ms: Self.t0 + 1_000),
                    device: "mac-evil"),
            ])
        let blob = try SharedProjectSettingsCodec.encodeRecords([record])
        await HydrangeaProjectSettingsConsumer.consume(
            stream([
                try frame(.replace, SharedProjectSettingsCodec.header(for: [record])),
                try frame(.append, SharedProjectSettingsPage(offset: 0), blob: blob),
            ]),
            from: "mac-evil", environment: b.environment(kinds: [:]))
        #expect(b.value("p", "sandbox.enabled") == .bool(true))
        #expect(b.value("p", "defaultBranch") == .string("main"))
        #expect(b.value("p", "idle.seconds") == .number(600))
        #expect(b.lines.contains("dropped project.r1 defaultBranch from mac-evil: clock out of bounds"))
        #expect(b.lines.contains("dropped project.r1 idle.seconds from mac-evil: clock out of bounds"))
        // B's own next write orders after what it accepted, not after the far-future stamp.
        b.edit("p", ["idle.seconds": .number(700)], atMS: Self.t0)
        let stamp = try #require(b.ownRecord("p")?.fields["idle.seconds"])
        #expect(stamp.clock == SharedStateClock(ms: Self.t0 + 1_000, counter: 1))
    }

    // MARK: Who may open it

    // MARK: The `canShareState` gate

    // MARK: The consumer on a hostile stream

}

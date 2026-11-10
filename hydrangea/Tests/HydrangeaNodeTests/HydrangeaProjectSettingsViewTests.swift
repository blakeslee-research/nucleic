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

private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ line: String) { lock.withLock { storage.append(line) } }
    var lines: [String] { lock.withLock { storage } }
}

private final class AppliedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int] = []
    func add(_ count: Int) { lock.withLock { storage.append(count) } }
    var counts: [Int] { lock.withLock { storage } }
}

/// A convergence host that implements only the shared project settings hooks.
private final class SettingsOnlyDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let records: [SharedProjectSettingsRecord]
    private var deliveries: [String] = []

    init(records: [SharedProjectSettingsRecord]) { self.records = records }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] { [] }
    func sharedProjectSettingsRecords() async -> [SharedProjectSettingsRecord] { records }
    func applySharedProjectSettings(
        _ records: [SharedProjectSettingsRecord], from deviceID: String
    ) async {
        lock.withLock { deliveries.append("\(records.map(\.key).joined(separator: ","))@\(deviceID)") }
    }

    var delivered: [String] { lock.withLock { deliveries } }
}

private func settingsNode(convergence: (any HydrangeaConvergenceHostDelegate)?) -> HydrangeaNode {
    var delegates = HydrangeaNode.Delegates(
        host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(), dispatch: nil)
    delegates.convergence = convergence
    var dependencies = HydrangeaNodeServerDependencies.live(
        hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
    dependencies.ownerDeviceIDProvider = HydrangeaOwnerDeviceIDProvider()
    dependencies.ownerDeviceIDProvider.install("mac-self")
    return HydrangeaNode(
        uncheckedForTesting: HydrangeaNode.Configuration(
            hostName: "Project Settings Test", selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-project-settings-\(UUID().uuidString)"),
            profile: .headless),
        delegates: delegates, serverDependencies: dependencies)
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

    @Test func aTieOnTheClockGoesToTheDeviceID() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        b.register("p", identity: Self.repo)
        // Both write in the same millisecond, before either hears of the other.
        a.edit("p", ["defaultBranch": .string("from-a")], atMS: Self.t0 + 1_000)
        b.edit("p", ["defaultBranch": .string("from-b")], atMS: Self.t0 + 1_000)
        let toB = try await open(server: a, reader: b)
        let toA = try await open(server: b, reader: a)
        // "mac-b" > "mac-a": B's write wins on both Macs.
        #expect(await eventually {
            a.value("p", "defaultBranch") == .string("from-b")
                && b.value("p", "defaultBranch") == .string("from-b")
        })
        await toB.close()
        await toA.close()
    }

    @Test func anUnregisteredProjectIgnoresRecordsUntilItIsRegistered() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        a.edit("p", ["defaultBranch": .string("develop"), "sandbox.enabled": .bool(true)], atMS: Self.t0 + 1_000)
        let toB = try await open(server: a, reader: b)

        // B holds the record (dormant) but has no project for it: nothing applied.
        #expect(await eventually { b.wireRecords.map(\.key) == ["project.r1"] })
        #expect(b.appliedLog.isEmpty)
        #expect(b.value("p", "defaultBranch") == nil)

        // The repo is registered later, as a clone with no origin: the shared settings apply then.
        b.register("later", identity: Self.repoNoOrigin)
        #expect(b.value("later", "defaultBranch") == .string("develop"))
        #expect(b.value("later", "sandbox.enabled") == .bool(true))

        // A different repo stays untouched.
        b.register("other", identity: SharedProjectIdentity(rootCommitSHA: "r9", normalizedRemote: "h/other"))
        #expect(b.value("other", "defaultBranch") == .string("main"))
        await toB.close()
    }

    // MARK: A fork and its upstream

    /// The review's repro: a fork and its upstream registered on one Mac. Seeding made the second
    /// repo write into the first one's record (same root commit, same natural key), so a change to
    /// the fork's settings landed in the upstream. Whichever registers first owns the key; the
    /// other shares nothing, and says so.
    @Test func aForkAndItsUpstreamOnOneMacNeverShareARecord() async throws {
        for forkFirst in [false, true] {
            let mac = FakeMac("mac-a", nowMS: Self.t0)
            if forkFirst {
                mac.register("fork", identity: Self.fork)
                mac.register("up", identity: Self.repo)
            } else {
                mac.register("up", identity: Self.repo)
                mac.register("fork", identity: Self.fork)
            }
            let owner = forkFirst ? "fork" : "up"
            let blocked = forkFirst ? "up" : "fork"
            #expect(mac.lines.contains("identity-conflict \(blocked) project.r1"), "forkFirst=\(forkFirst)")
            #expect(mac.wireRecords.count == 1)
            #expect(mac.ownRecord(blocked) == nil)
            #expect(mac.ownRecord(owner)?.identity == (forkFirst ? Self.fork : Self.repo))

            // The blocked repo's edit lands nowhere: not in the owner, not on the wire.
            mac.edit(blocked, ["sandbox.enabled": .bool(true)], atMS: Self.t0 + 1_000)
            #expect(mac.value(blocked, "sandbox.enabled") == .bool(true))
            #expect(mac.value(owner, "sandbox.enabled") == .bool(false))
            #expect(mac.wireRecords.allSatisfy { $0.fields["sandbox.enabled"] == nil })

            // The owner's edit stays the owner's.
            mac.edit(owner, ["idle.seconds": .number(900)], atMS: Self.t0 + 2_000)
            #expect(mac.value(blocked, "idle.seconds") == .number(600))

            // A second Mac holding the upstream takes the upstream's settings, and only those.
            let reader = FakeMac("mac-b", nowMS: Self.t0)
            reader.register("up", identity: Self.repo)
            let link = try await open(server: mac, reader: reader)
            #expect(await eventually { reader.received("project.r1")?.fields["idle.seconds"] != nil })
            #expect(reader.value("up", "idle.seconds") == (forkFirst ? .number(600) : .number(900)))
            #expect(reader.value("up", "sandbox.enabled") == .bool(false))
            if forkFirst {
                #expect(reader.lines.contains("skipped project.r1 from mac-a: identity-conflict"))
            }
            await link.close()
        }
    }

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

    @Test func localOnlyFieldsNeverTravel() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        a.register(
            "p", identity: Self.repo,
            localOnly: ["worktreeBase": .string("/Volumes/x"), "sandbox.allowHostExec": .bool(true)])
        a.edit("p", ["defaultBranch": .string("develop")], atMS: Self.t0 + 1_000)
        // What the producer puts on the wire carries no local-only field.
        let sink = LoopbackSink()
        let producer = try await HydrangeaProjectSettingsProducer.open(
            request(from: "mac-b"), sink: sink,
            environment: a.environment(kinds: ["mac-a": .mac, "mac-b": .mac]))
        var blobs: [Data] = []
        for await frame in sink.frames {
            if let blob = frame.blob { blobs.append(blob) }
            if frame.mode == .append { break }
        }
        let text = String(decoding: blobs.reduce(Data(), +), as: UTF8.self)
        #expect(text.contains("defaultBranch"))
        #expect(!text.contains("worktreeBase"))
        #expect(!text.contains("allowHostExec"))
        #expect(!text.contains("/Volumes/x"))
        await producer.cancel()
        sink.close()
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

    @Test func aChangeAfterTheViewIsOpenReachesThePeerWithoutAReopen() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let b = FakeMac("mac-b", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        b.register("p", identity: Self.repo)
        let toB = try await open(server: a, reader: b)
        a.edit("p", ["idle.seconds": .number(900)], atMS: Self.t0 + 1_000)
        #expect(await eventually { b.value("p", "idle.seconds") == .number(900) })
        a.edit("p", ["idle.seconds": .number(300)], atMS: Self.t0 + 2_000)
        #expect(await eventually { b.value("p", "idle.seconds") == .number(300) })
        // A clear travels too.
        a.edit("p", ["exec.setup": .string("make setup")], atMS: Self.t0 + 3_000)
        #expect(await eventually { b.held("p") == ["exec.setup"] })
        b.confirm("p", field: "exec.setup")
        a.edit("p", ["exec.setup": .null], atMS: Self.t0 + 4_000)
        #expect(await eventually { b.held("p") == ["exec.setup"] })
        b.confirm("p", field: "exec.setup")
        #expect(b.value("p", "exec.setup") == .null)
        await toB.close()
    }

    /// Every field the app shares, in the shape the app writes it, through the policy the app
    /// declares: what lands, what waits, and that each value arrives as written once confirmed.
    @Test func theAppsFifteenFieldsRoundTripThroughThePolicy() async throws {
        let values: [String: JSONValue] = [
            "defaultBranch": .string("develop"),
            "ship.target": .string("release"),
            "suppressPushPRPrompt": .bool(true),
            "defaultBackend": .string("codex"),
            "sandbox.enabled": .bool(true),
            "sandbox.image": .string("registry.example/agent:7"),
            "sandbox.idleTimeoutSeconds": .number(1800),
            "sandbox.sshOverCloudflared": .bool(true),
            "trunk.enabled": .bool(true),
            "trunk.branch": .string("shared/trunk-2"),
            "trunk.prelandHook": .string("make check"),
            "trunk.keepWarmIdleSeconds": .number(12),
            "setupPolicy": .string("warn"),
            "setupScript": .string("make setup"),
            "mcp.overrides": .array([
                .object([
                    "approvalMode": .string("gated"), "enabled": .bool(false),
                    "serverID": .string("github"),
                ])
            ]),
        ]
        #expect(Set(values.keys) == FieldTable.app.policy.shared)
        #expect(values.count == 15)
        let a = FakeMac("mac-a", nowMS: Self.t0, table: .app)
        let b = FakeMac("mac-b", nowMS: Self.t0, table: .app)
        a.register("p", identity: Self.repo)
        b.register("p", identity: Self.repo)
        let toB = try await open(server: a, reader: b)
        a.edit("p", values, atMS: Self.t0 + 1_000)

        // Code that runs, and changes that widen authority, wait; everything else lands.
        let waits = ["setupScript", "trunk.prelandHook", "sandbox.image", "ship.target", "suppressPushPRPrompt"]
        #expect(await eventually { b.held("p") == waits.sorted() })
        for (field, value) in values where !waits.contains(field) {
            #expect(b.value("p", field) == value, "\(field)")
        }
        for field in waits {
            #expect(b.value("p", field) == FieldTable.app.defaults[field], "\(field)")
            b.confirm("p", field: field)
        }
        // Confirmed, every value is the one written: strings, numbers, booleans, the array.
        for (field, value) in values {
            #expect(b.value("p", field) == value, "\(field)")
        }

        // And back. Clears and narrowings apply at once; the scripts and the sandbox turning off
        // wait.
        let back: [String: JSONValue] = [
            "ship.target": .null, "sandbox.image": .null, "setupScript": .null,
            "trunk.prelandHook": .null, "defaultBackend": .null, "sandbox.enabled": .bool(false),
            "suppressPushPRPrompt": .bool(false), "mcp.overrides": .array([]),
        ]
        a.edit("p", back, atMS: Self.t0 + 2_000)
        #expect(await eventually { b.held("p") == ["sandbox.enabled", "setupScript", "trunk.prelandHook"] })
        for field in ["ship.target", "sandbox.image", "defaultBackend", "suppressPushPRPrompt", "mcp.overrides"] {
            #expect(b.value("p", field) == back[field], "\(field)")
        }
        #expect(b.value("p", "sandbox.enabled") == .bool(true))
        #expect(b.value("p", "setupScript") == .string("make setup"))
        await toB.close()
    }

    // MARK: Bootstrap

    /// Two Macs bring different pre-existing values for a field; a third, with none of its own,
    /// leaves the field at its default whichever arrives first. One value alone still fills it.
    @Test func twoDifferentClockZeroValuesLeaveAThirdMacAtItsDefault() async throws {
        for aFirst in [true, false] {
            let a = FakeMac("mac-a", nowMS: Self.t0)
            let b = FakeMac("mac-b", nowMS: Self.t0)
            let c = FakeMac("mac-c", nowMS: Self.t0)
            a.register("p", identity: Self.repo, values: ["idle.seconds": .number(900)])
            b.register("p", identity: Self.repo, values: ["idle.seconds": .number(1200)])
            c.register("p", identity: Self.repo)
            let (first, second) = aFirst ? (a, b) : (b, a)
            let one = try await open(server: first, reader: c)
            // The only value so far fills the field left at its default.
            let firstValue = first.value("p", "idle.seconds")
            #expect(await eventually { c.value("p", "idle.seconds") == firstValue })
            let two = try await open(server: second, reader: c)
            // A second, different one: the field goes back to its default, in either order.
            #expect(await eventually { c.value("p", "idle.seconds") == .number(600) }, "aFirst=\(aFirst)")
            #expect(c.ownRecord("p")?.fields["idle.seconds"] == nil)
            // Each of the two keeps its own.
            let ab = try await open(server: a, reader: b)
            #expect(await eventually { b.received("project.r1")?.fields["idle.seconds"]?.value == .number(900) })
            #expect(b.value("p", "idle.seconds") == .number(1200))
            // A stamped write ends the contest everywhere.
            a.edit("p", ["idle.seconds": .number(300)], atMS: Self.t0 + 1_000)
            #expect(await eventually {
                c.value("p", "idle.seconds") == .number(300) && b.value("p", "idle.seconds") == .number(300)
            })
            await one.close()
            await two.close()
            await ab.close()
        }
    }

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

    @Test func aResyncStartsTheSnapshotOver() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        a.edit("p", ["defaultBranch": .string("develop")], atMS: Self.t0 + 1_000)
        let sink = LoopbackSink()
        let producer = try await HydrangeaProjectSettingsProducer.open(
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
                _ = try await HydrangeaProjectSettingsProducer.open(
                    request(from: "peer"), sink: LoopbackSink(), environment: environment)
            }
        }
        // Not paired at all.
        let unpaired = a.environment(kinds: [:])
        await #expect(throws: LiveViewTerminated(reason: .forbidden)) {
            _ = try await HydrangeaProjectSettingsProducer.open(
                request(from: "stranger"), sink: LoopbackSink(), environment: unpaired)
        }
    }

    // MARK: The `canShareState` gate

    /// A peer that does not advertise the bit (or whose Welcome is not held) is refused the view
    /// (`unsupported`), and the skip is logged once; a peer with the bit is served as before.
    @Test func aPeerWithoutCanShareStateIsNotServed() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        a.register("p", identity: Self.repo)
        for shares in [false as Bool?, nil] {
            let log = LineBox()
            var environment = a.environment(kinds: ["peer-0123456789": .mac], sharesState: { _ in shares })
            environment.log = { log.add($0) }
            for _ in 0..<2 {
                await #expect(throws: LiveViewTerminated(reason: .unsupported)) {
                    _ = try await HydrangeaProjectSettingsProducer.open(
                        request(from: "peer-0123456789"), sink: LoopbackSink(), environment: environment)
                }
            }
            #expect(log.lines == [
                "project settings: peer peer-012 does not advertise canShareState; not syncing"
            ])
        }
        let sink = LoopbackSink()
        let producer = try await HydrangeaProjectSettingsProducer.open(
            request(from: "peer"), sink: sink,
            environment: a.environment(kinds: ["peer": .mac], sharesState: { _ in true }))
        await producer.cancel()
        sink.close()
    }

    /// Records arriving from a peer without the bit are not applied; from one with it, they are.
    @Test func aPeerWithoutCanShareStateHasNoRecordsApplied() async throws {
        let record = SharedProjectSettingsRecord(
            key: "project.r1", identity: Self.repo,
            fields: ["defaultBranch": SharedProjectSettingsEntry(
                value: .string("develop"), clock: SharedStateClock(ms: Self.t0), device: "mac-b")])
        let frames = [
            try frame(.replace, SharedProjectSettingsCodec.header(for: [record])),
            try frame(
                .append, SharedProjectSettingsPage(offset: 0),
                blob: SharedProjectSettingsCodec.encodeRecords([record])),
        ]
        let skipped = FakeMac("mac-a", nowMS: Self.t0)
        skipped.register("p", identity: Self.repo)
        await HydrangeaProjectSettingsConsumer.consume(
            stream(frames), from: "mac-b",
            environment: skipped.environment(kinds: ["mac-b": .mac], sharesState: { _ in false }))
        #expect(skipped.received("project.r1") == nil)
        #expect(skipped.value("p", "defaultBranch") == .string("main"))

        let synced = FakeMac("mac-c", nowMS: Self.t0)
        synced.register("p", identity: Self.repo)
        await HydrangeaProjectSettingsConsumer.consume(
            stream(frames), from: "mac-b",
            environment: synced.environment(kinds: ["mac-b": .mac], sharesState: { _ in true }))
        #expect(synced.value("p", "defaultBranch") == .string("develop"))
    }

    @Test func aBadOrNewerChannelVersionIsRefused() async throws {
        let a = FakeMac("mac-a", nowMS: Self.t0)
        let environment = a.environment(kinds: ["peer": .mac])
        await #expect(throws: LiveViewTerminated(reason: .error)) {
            _ = try await HydrangeaProjectSettingsProducer.open(
                request(from: "peer", params: .string("nope")), sink: LoopbackSink(),
                environment: environment)
        }
        await #expect(throws: LiveViewTerminated(reason: .unsupported)) {
            _ = try await HydrangeaProjectSettingsProducer.open(
                request(from: "peer", params: .object(["channelVersion": .number(2)])),
                sink: LoopbackSink(), environment: environment)
        }
    }

    /// The node builds the view's environment from its convergence delegate: the host's records
    /// are what it serves, and every page reaches the host with the peer the view is open on (the
    /// transport's device, not the writer an entry names). A node without the delegate neither
    /// serves nor consumes the view.
    @Test func theNodeHandsTheHostThePeerTheViewIsOpenOn() async throws {
        let mine = SharedProjectSettingsRecord(key: "project.mine", identity: Self.repo)
        let delegate = SettingsOnlyDelegate(records: [mine])
        let node = settingsNode(convergence: delegate)
        var environment = try #require(await node.projectSettingsEnvironment())
        #expect(await environment.records() == [mine])
        // An unstarted node holds no Welcome, so the real check skips every peer; this test is
        // about the delegate hand-off, so let the peer through.
        let gated = environment
        environment.peerSharesState = { _ in true }
        let relayed = SharedProjectSettingsRecord(
            key: "project.r1", identity: Self.repo,
            fields: ["defaultBranch": SharedProjectSettingsEntry(
                value: .string("develop"), clock: SharedStateClock(ms: Self.t0), device: "mac-writer")])
        await HydrangeaProjectSettingsConsumer.consume(
            stream([
                try frame(.replace, SharedProjectSettingsCodec.header(for: [relayed])),
                try frame(
                    .append, SharedProjectSettingsPage(offset: 0),
                    blob: SharedProjectSettingsCodec.encodeRecords([relayed])),
            ]),
            from: "mac-relay", environment: environment)
        #expect(delegate.delivered == ["project.r1@mac-relay"])
        // The production wiring is the real check: no Welcome held, no sync.
        #expect(await gated.peerSharesState("mac-relay") == nil)
        // Nobody is paired with a node that never started: an opener is refused.
        await #expect(throws: LiveViewTerminated(reason: .forbidden)) {
            _ = try await HydrangeaProjectSettingsProducer.open(
                request(from: "mac-relay"), sink: LoopbackSink(), environment: environment)
        }
        let bare = settingsNode(convergence: nil)
        #expect(await bare.projectSettingsEnvironment() == nil)
        withExtendedLifetime(node) {}
    }

    // MARK: The consumer on a hostile stream

    @Test func aCutOrOutOfOrderStreamNeverHalfApplies() async throws {
        let applied = AppliedBox()
        var environment = FakeMac("mac-a", nowMS: Self.t0).environment(kinds: [:])
        environment.apply = { records, _ in applied.add(records.count) }
        let record = SharedProjectSettingsRecord(
            key: "project.r1", identity: Self.repo,
            fields: ["defaultBranch": SharedProjectSettingsEntry(
                value: .string("x"), clock: SharedStateClock(ms: Self.t0), device: "mac-b")])
        let blob = try SharedProjectSettingsCodec.encodeRecords([record])
        let frames = try [
            // An append before any header.
            frame(.append, SharedProjectSettingsPage(offset: 0), blob: blob),
            // A header, then a page at the wrong offset, then one that overruns the count.
            frame(.replace, SharedProjectSettingsHeader(count: 1, digest: "d")),
            frame(.append, SharedProjectSettingsPage(offset: 5), blob: blob),
            frame(.append, SharedProjectSettingsPage(offset: 0), blob: try SharedProjectSettingsCodec.encodeRecords([record, record])),
            // The good page.
            frame(.append, SharedProjectSettingsPage(offset: 0), blob: blob),
            // A blob that is not an array at all.
            frame(.replace, SharedProjectSettingsHeader(count: 1, digest: "d")),
            frame(.append, SharedProjectSettingsPage(offset: 0), blob: Data("{}".utf8)),
        ]
        await HydrangeaProjectSettingsConsumer.consume(stream(frames), from: "mac-b", environment: environment)
        #expect(applied.counts == [1])
    }

    /// One record this build cannot read must not strand the rest of the snapshot: pages are
    /// placed by their raw length, so the next page still lines up.
    @Test func aPageWithAnUnreadableRecordStillAdvancesTheOffset() async throws {
        let applied = AppliedBox()
        let log = LineBox()
        var environment = FakeMac("mac-a", nowMS: Self.t0).environment(kinds: [:])
        environment.apply = { records, _ in applied.add(records.count) }
        environment.log = { log.add($0) }
        func record(_ key: String) -> SharedProjectSettingsRecord {
            SharedProjectSettingsRecord(
                key: key, identity: Self.repo,
                fields: ["defaultBranch": SharedProjectSettingsEntry(
                    value: .string(key), clock: SharedStateClock(ms: Self.t0), device: "mac-b")])
        }
        let good = try ProtocolJSON.encode(record("project.a"))
        let first = Data("[{\"nokey\":1},".utf8) + good + Data("]".utf8)
        let second = try SharedProjectSettingsCodec.encodeRecords([record("project.b")])
        await HydrangeaProjectSettingsConsumer.consume(
            stream([
                try frame(.replace, SharedProjectSettingsHeader(count: 3, digest: "d")),
                try frame(.append, SharedProjectSettingsPage(offset: 0), blob: first),
                try frame(.append, SharedProjectSettingsPage(offset: 2), blob: second),
            ]),
            from: "mac-b", environment: environment)
        #expect(applied.counts == [1, 1])
        #expect(log.lines.contains("shared-state: project-settings page trimmed peer=mac-b unreadable=1 dropped=0"))
        // A digest that cannot match a snapshot read with a record missing is not news.
        #expect(!log.lines.contains { $0.contains("digest-mismatch") })
    }

    /// A snapshot longer than the record bound is applied up to the bound, page by page, and the
    /// rest dropped, rather than lost whole.
    @Test func aSnapshotPastTheRecordBoundIsAppliedUpToTheBound() async throws {
        let applied = AppliedBox()
        let log = LineBox()
        var environment = FakeMac("mac-a", nowMS: Self.t0).environment(kinds: [:])
        environment.apply = { records, _ in applied.add(records.count) }
        environment.log = { log.add($0) }
        let total = SharedProjectSettingsChannel.maxRecords + 70
        let records = (0..<total).map { index in
            SharedProjectSettingsRecord(
                key: String(format: "project.%05d", index),
                identity: SharedProjectIdentity(rootCommitSHA: String(format: "%05d", index), normalizedRemote: nil))
        }
        var frames = [try frame(.replace, SharedProjectSettingsCodec.header(for: records))]
        for page in SharedProjectSettingsCodec.pages(records, maxBytes: 1 << 20) {
            frames.append(try frame(.append, SharedProjectSettingsPage(offset: page.offset), blob: page.blob))
        }
        await HydrangeaProjectSettingsConsumer.consume(stream(frames), from: "mac-b", environment: environment)
        #expect(applied.counts.reduce(0, +) == SharedProjectSettingsChannel.maxRecords)
        #expect(log.lines.filter { $0.contains("truncated") } == [
            "shared-state: project-settings truncated peer=mac-b count=\(total) bound=\(SharedProjectSettingsChannel.maxRecords)"
        ])
        #expect(!log.lines.contains { $0.contains("page dropped") })
    }
}

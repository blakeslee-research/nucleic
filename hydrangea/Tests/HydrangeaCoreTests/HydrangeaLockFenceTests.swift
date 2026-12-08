import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §17.9 (fence + authority half): the landing host releases immediately; a
/// member without the landed content keeps seeing the lock held (`releasing — syncing
/// files`) until manifests + shards are held AND packs applied/refs fast-forwarded; two
/// contenders are never both granted; a diverged local branch never force-updates.
@Suite("Hydrangea lock release fence", .serialized, .localGitTransport)
struct HydrangeaLockFenceTests {
    private let projectUUID = UUID(uuidString: "5C6D7E8F-9A0B-4123-8456-0123456789AB")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 &+ 41) }))
    private let dev = LockDomain("dev")
    private var project: HydrangeaManifest.ProjectRef { .init(uuid: projectUUID) }

    private func sid(_ s: String) -> SessionID { SessionID(rawValue: s) }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-lock-fence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(root: URL, name: String) -> HydrangeaShardStore {
        HydrangeaShardStore(
            root: root.appendingPathComponent(name, isDirectory: true),
            keyProvider: { [key] _ in key })
    }

    /// Write one synthetic history manifest (single shard) into `store` and return its head.
    @discardableResult
    private func produceHistory(
        on store: HydrangeaShardStore, seq: UInt64, parent: String? = nil,
        payload: String? = nil, owner: String = "owner", generation: UInt64 = 1,
        keyGeneration: UInt64? = nil
    ) async throws -> (head: HydrangeaHead, manifestID: String) {
        let crypto = HydrangeaCrypto(projectKey: key)
        let sealed = try crypto.seal(Data((payload ?? "hist-\(seq)").utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let manifest = HydrangeaManifest(
            project: project, stream: .history, sessionID: nil, ownerDeviceID: owner,
            ownerGeneration: generation, snapshotSeq: seq, parentManifest: parent,
            payloadKind: .gitPack,
            shards: [.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))],
            createdAtMs: seq, keyGeneration: keyGeneration)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        let head = manifest.head(manifestID: sealedManifest.id)
        try await store.advanceHead(head)
        return (head, sealedManifest.id)
    }

    // MARK: - Landing host (degenerate case: zero added latency)

    @Test func foreignWriterAtOrPastNeverSatisfiesTheRequiredLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "member")
        _ = try await produceHistory(
            on: store, seq: 9, owner: "writer-B", generation: 8)
        let required = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: "writer-a-required", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-A")
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([required]) == false)
    }

    /// Two lanes and a bare required head: there is no non-arbitrary way to say which lane the old
    /// peer meant, and picking the highest or newest one would be exactly the cross-writer ordering
    /// the sharding model forbids. The fence still refuses.
    @Test func legacyNilWriterReleaseIsRefusedWhenTwoLanesExist() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "member")
        _ = try await produceHistory(
            on: store, seq: 4, payload: "a", owner: "writer-A", generation: 2)
        _ = try await produceHistory(
            on: store, seq: 9, payload: "b", owner: "writer-B", generation: 5)
        let required = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: "legacy-required", ownerGeneration: 2, snapshotSeq: 3)
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([required]) == false)
    }

    /// The ledger publication rides the manager's mutations in order; the fold shows the
    /// releasing fence while unobserved and the new holder after re-acquisition — and two
    /// contenders are never both holders (§17.9 loopback assertion, component form).
    @Test func managerPublishesLedgerAndNeverDoubleGrants() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "owner")
        let ledger = HydrangeaLockLedger(store: store, keyProvider: { [key] _ in key })
        let produced = try await produceHistory(on: store, seq: 1)

        let lm = HydrangeaLockManager()
        let projectRef = project
        await lm.setLedgerAppend { record in
            _ = try? await ledger.append(
                HydrangeaLockEvent(
                    kind: record.kind, domainRef: record.domain.ref,
                    sessionID: record.session?.rawValue, deviceID: "owner",
                    paths: record.paths,
                    requiredHeads: record.requiredHeads.isEmpty ? nil : record.requiredHeads),
                project: projectRef, ownerDeviceID: "owner", generation: 1)
        }

        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        let waiter = Task { await lm.acquire(sid("B"), domain: dev, files: ["x"]) }
        while await !lm.isWaiting(sid("B")) { try? await Task.sleep(for: .milliseconds(5)) }
        // Contention invariant: while A holds, B is queued — never both holders.
        let mid = await lm.state(in: dev)
        #expect(mid.holders.map(\.session) == [sid("A")])
        #expect(mid.waiters.map(\.session) == [sid("B")])

        await lm.release(sid("A"), paths: ["x"], requiredHeads: [produced.head])
        #expect(await waiter.value == .granted)
        await lm.ledgerQuiesce()

        let fold = try await ledger.fold(projectUUID: projectUUID)
        let devFold = fold.domains["dev"]
        #expect(devFold?.held["x"]?.sessionID == "B")     // re-acquire superseded the fence
        #expect(devFold?.releasing.isEmpty == true)
        #expect(devFold?.waiters.isEmpty == true)
    }

    // MARK: - Packs applied + refs fast-forwarded (real git)

    // MARK: - A fence never blocks its own releaser, and is always escapable

    /// A synthetic head: these four tests stub the fence verdict outright (`setFenceCheck`), so
    /// the head is only an opaque token for "this release is fenced" — nothing reads its content.
    private func head(_ seq: UInt64) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
            manifestID: "m-\(seq)", ownerGeneration: 1, snapshotSeq: seq)
    }
}

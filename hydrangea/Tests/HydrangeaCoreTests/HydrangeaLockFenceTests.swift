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

    /// The landing host holds `requiredHeads` by construction, so a fenced release frees the
    /// path immediately — a waiter is granted with no extra round anywhere (§17.4).
    @Test func landingHostReleasesImmediately() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "owner")
        let produced = try await produceHistory(on: store, seq: 1)

        let lm = HydrangeaLockManager()
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })
        await lm.setFenceCheck { await fence.satisfied($0) }

        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        let waiter = Task { await lm.acquire(sid("B"), domain: dev, files: ["x"]) }
        while await !lm.isWaiting(sid("B")) { try? await Task.sleep(for: .milliseconds(5)) }
        await lm.release(sid("A"), paths: ["x"], requiredHeads: [produced.head])
        #expect(await waiter.value == .granted)      // no releasing limbo on the landing host
        #expect(await lm.releasingPaths(in: dev).isEmpty)
    }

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

    @Test func sameWriterAtOrPastSatisfiesTheRequiredLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "member")
        _ = try await produceHistory(
            on: store, seq: 3, owner: "writer-A", keyGeneration: 7)
        let required = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: "writer-a-required", ownerGeneration: 1, snapshotSeq: 2,
            ownerDeviceID: "writer-A", keyGeneration: 7)
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([required]))
    }

    @Test func keyGenerationMismatchNeverSatisfiesTheRequiredLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "member")
        let produced = try await produceHistory(
            on: store, seq: 3, owner: "writer-A", keyGeneration: 7)
        let required = HydrangeaHead(
            key: produced.head.key, manifestID: produced.head.manifestID,
            ownerGeneration: produced.head.ownerGeneration,
            snapshotSeq: produced.head.snapshotSeq,
            ownerDeviceID: produced.head.ownerDeviceID, keyGeneration: 8)
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([required]) == false)
    }

    /// A peer that predates writer discrimination releases with `ownerDeviceID` nil. Keying the
    /// lookup off that bare head found no lane at all, so the fence refused forever and the lock
    /// parked in `releasing` — a mixed-version deadlock. One lane is an unambiguous answer, so the
    /// bare head resolves to it exactly as `HydrangeaShardStore.legacyProjection` would.
    @Test func legacyNilWriterReleaseResolvesAgainstTheProjectsOnlyLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "member")
        _ = try await produceHistory(on: store, seq: 4, owner: "writer-A", generation: 2)
        let required = HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: "legacy-required", ownerGeneration: 2, snapshotSeq: 3)
        #expect(required.ownerDeviceID == nil)
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([required]))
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

    /// A project whose only lane for the stream is itself unattributed (another legacy peer's own
    /// unproven head) has nothing for the single-lane relaxation to stand in for: an unattributed
    /// lane proves that some head is at this position, not that this required writer's is. The
    /// fence still refuses.
    @Test func legacyNilWriterReleaseRefusedWhenOnlyLaneIsUnknown() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("member", isDirectory: true),
            keyProvider: { _ in nil })
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        try await store.advanceHead(HydrangeaHead(
            key: streamKey, manifestID: "unknown-lane", ownerGeneration: 1, snapshotSeq: 1))
        let required = HydrangeaHead(
            key: streamKey, manifestID: "legacy-required", ownerGeneration: 1, snapshotSeq: 1)
        #expect(required.ownerDeviceID == nil)
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([required]) == false)
    }

    /// Session-scoped streams are never writer-discriminated, so the store keeps one unattributed
    /// lane per stream and a release's bare required head resolves to it exactly. Before this the
    /// single-named-lane rule refused every such head (its only lane is always unattributed), and
    /// each session-stream release parked the path in `releasing` forever — the hundreds of stuck
    /// "Syncing files" rows that survived restarts through the lock ledger.
    @Test func sessionStreamReleaseResolvesAgainstItsUnattributedLane() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("member", isDirectory: true),
            keyProvider: { _ in nil })
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: "S1")
        #expect(!HydrangeaStoredHeadKey.isWriterDiscriminated(streamKey))
        try await store.advanceHead(HydrangeaHead(
            key: streamKey, manifestID: "session-head", ownerGeneration: 1, snapshotSeq: 7))
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([HydrangeaHead(
            key: streamKey, manifestID: "at-required", ownerGeneration: 1, snapshotSeq: 7)]))
        #expect(await fence.satisfied([HydrangeaHead(
            key: streamKey, manifestID: "behind-required", ownerGeneration: 1, snapshotSeq: 3)]))
        // Still strict on position: a pin the local chain has not reached keeps refusing.
        #expect(await fence.satisfied([HydrangeaHead(
            key: streamKey, manifestID: "ahead-required", ownerGeneration: 1,
            snapshotSeq: 8)]) == false)
        // And on the stream: another session's chain proves nothing about this one.
        #expect(await fence.satisfied([HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: "S2"),
            manifestID: "other-session", ownerGeneration: 1, snapshotSeq: 1)]) == false)
    }

    /// The legacy path loosens nothing for a head that *does* name a writer: with the same two
    /// lanes present, the named lane is still matched exactly and an unknown writer still refuses.
    @Test func namedWriterStrictnessIsUnchangedByTheLegacyPath() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root, name: "member")
        _ = try await produceHistory(
            on: store, seq: 4, payload: "a", owner: "writer-A", generation: 2)
        _ = try await produceHistory(
            on: store, seq: 9, payload: "b", owner: "writer-B", generation: 5)
        let streamKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)
        let fence = HydrangeaLockFence(
            store: store, keyProvider: { [key] _ in key }, repoPath: { _ in nil })

        #expect(await fence.satisfied([HydrangeaHead(
            key: streamKey, manifestID: "a-required", ownerGeneration: 2, snapshotSeq: 3,
            ownerDeviceID: "writer-A")]))
        // Writer-B is far ahead, but that proves nothing about writer-A's pin at seq 5.
        #expect(await fence.satisfied([HydrangeaHead(
            key: streamKey, manifestID: "a-required", ownerGeneration: 2, snapshotSeq: 5,
            ownerDeviceID: "writer-A")]) == false)
        #expect(await fence.satisfied([HydrangeaHead(
            key: streamKey, manifestID: "c-required", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "writer-C")]) == false)
    }

    /// A member that does NOT hold the landed content keeps the path blocked
    /// (`releasing — syncing files`); it frees only once the chain syncs (§17.4 stage 2).
    @Test func strugglerKeepsSeeingHeldUntilContentArrives() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let ownerStore = makeStore(root: root, name: "owner")
        let memberStore = makeStore(root: root, name: "member")
        let produced = try await produceHistory(on: ownerStore, seq: 1)

        // The member's lock manager (folded view driver) with its own store-backed fence.
        let lm = HydrangeaLockManager()
        let fence = HydrangeaLockFence(
            store: memberStore, keyProvider: { [key] _ in key }, repoPath: { _ in nil })
        await lm.setFenceCheck { await fence.satisfied($0) }

        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        await lm.release(sid("A"), paths: ["x"], requiredHeads: [produced.head])

        // Published but not observed: the path stays blocked, acquires queue.
        #expect(await lm.releasingPaths(in: dev) == ["x"])
        let waiter = Task { await lm.acquire(sid("B"), domain: dev, files: ["x"]) }
        while await !lm.isWaiting(sid("B")) { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await lm.isWaiting(sid("B")))

        // The content arrives (chain sync) ⇒ recheck clears the fence and grants the waiter.
        let mesh = MeshStores(["owner": ownerStore])
        let coordinator = HydrangeaSyncCoordinator(
            store: memberStore, keyProvider: { [key] _ in key }, transport: mesh.transport())
        await coordinator.observeHeadAdvanced(produced.head, from: "owner")
        await lm.recheckFences()
        #expect(await waiter.value == .granted)
        #expect(await lm.releasingPaths(in: dev).isEmpty)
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

    /// End-to-end §17.4 stage 2 on a real repo pair: the owner lands a commit on `dev` and
    /// produces the base-history manifest; a member holding only the older clone satisfies
    /// the fence only after the fence itself applies the pack and fast-forwards its local
    /// `dev` — and a diverged local `dev` is never force-updated.
    @Test func fenceAppliesPacksAndFastForwardsLocalBranch() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitRunner()

        // Owner repo: dev @ c1 → c2.
        let ownerRepo = root.appendingPathComponent("owner-repo").path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: ownerRepo), withIntermediateDirectories: true)
        try await git.checked(["init", "-b", "dev"], in: ownerRepo)
        try await git.checked(["config", "user.name", "Fixture"], in: ownerRepo)
        try await git.checked(["config", "user.email", "fixture@test.local"], in: ownerRepo)
        try await git.checked(["config", "commit.gpgsign", "false"], in: ownerRepo)
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: ownerRepo).appendingPathComponent("a.txt"))
        try await git.checked(["add", "-A"], in: ownerRepo)
        try await git.checked(["commit", "--allow-empty", "-m", "c1"], in: ownerRepo)
        let c1 = try await git.checked(["rev-parse", "dev"], in: ownerRepo)

        // Member clone at c1 (the straggler's local state). `clone` does not carry the source's
        // LOCAL config, so the identity has to be set again here — this repo commits below
        // ("local divergence"), and without it the commit fails on any machine with no global
        // git identity (a fresh CI runner, or a dev box that has never set one).
        let memberRepo = root.appendingPathComponent("member-repo").path
        try await git.checked(["clone", "--branch", "dev", ownerRepo, memberRepo], in: root.path)
        try await git.checked(["config", "user.name", "Fixture"], in: memberRepo)
        try await git.checked(["config", "user.email", "fixture@test.local"], in: memberRepo)
        try await git.checked(["config", "commit.gpgsign", "false"], in: memberRepo)

        // Owner lands c2 and produces the base-history manifest at the landing site (§6.6).
        try Data("two\n".utf8).write(to: URL(fileURLWithPath: ownerRepo).appendingPathComponent("b.txt"))
        try await git.checked(["add", "-A"], in: ownerRepo)
        try await git.checked(["commit", "--allow-empty", "-m", "c2"], in: ownerRepo)
        let c2 = try await git.checked(["rev-parse", "dev"], in: ownerRepo)

        let ownerStore = makeStore(root: root, name: "owner-store")
        let snapshotter = HydrangeaSnapshotter(
            git: git, store: ownerStore, keyProvider: { [key] _ in key })
        _ = try await snapshotter.snapshotHistory(
            project: project, sessionID: nil, repoPath: ownerRepo, ref: "refs/heads/dev",
            originSafeSHA: c1, ownerDeviceID: "owner", ownerGeneration: 1)
        let chainKey = HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil)
        let head = try #require(await ownerStore.heads(projectUUID: projectUUID)[chainKey])

        // Member fence: fails while the chain isn't held locally…
        let memberStore = makeStore(root: root, name: "member-store")
        let fence = HydrangeaLockFence(
            git: git, store: memberStore, keyProvider: { [key] _ in key },
            repoPath: { [projectUUID] in $0 == projectUUID ? memberRepo : nil })
        #expect(await fence.satisfied([head]) == false)

        // …then, once the chain syncs, it applies the pack and fast-forwards local `dev`.
        let mesh = MeshStores(["owner": ownerStore])
        let coordinator = HydrangeaSyncCoordinator(
            store: memberStore, keyProvider: { [key] _ in key }, transport: mesh.transport())
        await coordinator.observeHeadAdvanced(head, from: "owner")
        #expect(await fence.satisfied([head]) == true)
        let memberDev = try await git.checked(["rev-parse", "refs/heads/dev"], in: memberRepo)
        #expect(memberDev == c2)

        // Diverged local branch (§17.8 non-FF row): never force — the fence fails instead.
        try await git.checked(["reset", "--hard", c1], in: memberRepo)
        try Data("theirs\n".utf8).write(
            to: URL(fileURLWithPath: memberRepo).appendingPathComponent("c.txt"))
        try await git.checked(["add", "-A"], in: memberRepo)
        try await git.checked(["commit", "--allow-empty", "-m", "local divergence"], in: memberRepo)
        let diverged = try await git.checked(["rev-parse", "refs/heads/dev"], in: memberRepo)
        #expect(await fence.satisfied([head]) == false)
        let after = try await git.checked(["rev-parse", "refs/heads/dev"], in: memberRepo)
        #expect(after == diverged)  // untouched
    }

    // MARK: - A fence never blocks its own releaser, and is always escapable

    /// The reported stall: a chat autoships, the landing-driven release fences its files, the
    /// fence doesn't satisfy — and the chat's NEXT edit to one of its own files queues forever
    /// behind its own release, with no holder to name and no card to release. A fence guards the
    /// handoff to a different consumer; the releasing session is exempt from it, exactly as it is
    /// exempt from its own held locks.
    @Test func fencedReleaseDoesNotBlockTheReleasingSession() async throws {
        let lm = HydrangeaLockManager()
        await lm.setFenceCheck { _ in false }  // never satisfied

        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        await lm.releaseAll(sid("A"), requiredHeads: [head(1)])
        #expect(await lm.releasingPaths(in: dev) == ["x"])

        // The releaser walks straight back in…
        #expect(await lm.wouldBlock(sid("A"), domain: dev, files: ["x"]) == false)
        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        // …and re-acquiring supersedes the stale fence rather than leaving it to block others.
        #expect(await lm.releasingPaths(in: dev).isEmpty)
        // Everyone else is still held out — by the hold now, as they were by the fence before.
        #expect(await lm.wouldBlock(sid("B"), domain: dev, files: ["x"]) == true)
    }

    /// A different session IS blocked by the fence — the property the exemption must not weaken.
    @Test func fencedReleaseStillBlocksEveryOtherSession() async throws {
        let lm = HydrangeaLockManager()
        await lm.setFenceCheck { _ in false }

        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        await lm.releaseAll(sid("A"), requiredHeads: [head(1)])
        #expect(await lm.wouldBlock(sid("B"), domain: dev, files: ["x"]) == true)
    }

    /// The manual escape hatch (`forceReleaseLocks` → unfenced `releaseAll`) has to reach a fence
    /// the session left parked while holding nothing at all — the state after a landing-driven
    /// release whose fence never satisfies. It previously took the `held-nothing` branch and never
    /// touched `releasing`, so the one documented way out could not clear the one thing blocking.
    @Test func unfencedReleaseAllClearsAParkedFenceAndGrantsTheWaiter() async throws {
        let lm = HydrangeaLockManager()
        await lm.setFenceCheck { _ in false }

        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        await lm.releaseAll(sid("A"), requiredHeads: [head(1)])
        let waiter = Task { await lm.acquire(sid("B"), domain: dev, files: ["x"]) }
        while await !lm.isWaiting(sid("B")) { try? await Task.sleep(for: .milliseconds(5)) }

        await lm.releaseAll(sid("A"))  // the button: unfenced, and A holds nothing
        #expect(await waiter.value == .granted)
        #expect(await lm.releasingPaths(in: dev).isEmpty)
    }

    /// A table holding only fenced paths is NOT idle: the host's reconcile driver parks on
    /// `isIdle()`, and it is the only thing that re-drives an unsatisfied fence on a cadence.
    /// Reporting idle here is what let a stuck fence go unre-checked indefinitely.
    @Test func aParkedFenceKeepsTheTableBusy() async throws {
        let lm = HydrangeaLockManager()
        await lm.setFenceCheck { _ in false }

        #expect(await lm.isIdle())
        #expect(await lm.acquire(sid("A"), domain: dev, files: ["x"]) == .granted)
        await lm.releaseAll(sid("A"), requiredHeads: [head(1)])
        #expect(await lm.isIdle() == false)  // nothing held, nobody queued — but `x` is blocked

        await lm.releaseAll(sid("A"))
        #expect(await lm.isIdle())
    }

    /// A synthetic head: these four tests stub the fence verdict outright (`setFenceCheck`), so
    /// the head is only an opaque token for "this release is fenced" — nothing reads its content.
    private func head(_ seq: UInt64) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
            manifestID: "m-\(seq)", ownerGeneration: 1, snapshotSeq: seq)
    }
}

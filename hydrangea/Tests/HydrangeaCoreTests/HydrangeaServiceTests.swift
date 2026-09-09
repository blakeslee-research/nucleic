import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_SHARDING §15 phase 3 (service half): enrollment as an honest inability, the
/// produce-on-tick pipeline (worktree + session history + project-base history), cadence
/// gating, head announcements, and key custody with injectable escrow.
@Suite("Hydrangea service", .serialized)
struct HydrangeaServiceTests {
    private let projectUUID = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!

    private struct Fixture {
        let git = GitRunner()
        let root: URL
        var repo: String { root.appendingPathComponent("repo").path }
        var sessionWT: String { root.appendingPathComponent("wt").path }
        var hydrangeaRoot: URL { root.appendingPathComponent("hydrangea-root") }

        @discardableResult
        func sh(_ args: [String], in path: String) async throws -> String {
            try await git.checked(args, in: path)
        }

        func write(_ name: String, _ contents: String, in dir: String) throws {
            try Data(contents.utf8).write(
                to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-service-\(UUID().uuidString)", isDirectory: true)
        let f = Fixture(root: root)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repo), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repo)
        try await f.sh(["config", "user.name", "Fixture"], in: f.repo)
        try await f.sh(["config", "user.email", "fixture@test.local"], in: f.repo)
        // A throwaway fixture repo must not inherit the developer's commit signing: an agent-backed
        // signer (1Password, gpg-agent, a hardware key) fails or prompts in a test process, which
        // fails the whole suite at `commit` for reasons that have nothing to do with what is under
        // test.
        try await f.sh(["config", "commit.gpgsign", "false"], in: f.repo)
        try await f.sh(["config", "tag.gpgsign", "false"], in: f.repo)
        try f.write("README.md", "hydrangea service fixture\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "-m", "init"], in: f.repo)
        return f
    }

    @MainActor
    private func makeService(_ f: Fixture) -> HydrangeaService {
        HydrangeaService(root: f.hydrangeaRoot, ownerDeviceID: { "host-A" })
    }

    @MainActor
    private func makeSession(_ f: Fixture) async throws -> HydrangeaService.SessionInput {
        try await f.sh(["worktree", "add", f.sessionWT, "-b", "nucleic/svc-session", "main"], in: f.repo)
        try f.write("work.txt", "uncommitted work\n", in: f.sessionWT)
        return HydrangeaService.SessionInput(
            sessionID: "svc-1", worktreePath: f.sessionWT, branch: "nucleic/svc-session",
            baseSHA: try await f.sh(["rev-parse", "main"], in: f.repo),
            project: HydrangeaService.ProjectInput(
                uuid: projectUUID, displayName: "Test Project",
                rootPath: f.repo, defaultBranch: "main"))
    }

    // MARK: - Produce pipeline

    @MainActor
    @Test func tickProducesAllStreamsAndAnnouncesHeads() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)

        var announced: [HydrangeaStreamKey] = []
        service.onHeadAdvanced = { announced.append($0.key) }
        await service.tick(sessions: [session])

        let heads = await service.store.heads(projectUUID: projectUUID)
        // The worktree snapshot, the session-branch history chain, and the per-project base
        // chain (the future release fence's carrier) all advanced.
        #expect(heads[HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")] != nil)
        #expect(heads[HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: "svc-1")] != nil)
        #expect(heads[HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .history, sessionID: nil)] != nil)
        #expect(Set(announced) == Set(heads.keys))

        // The serve-all snapshot covers this project (the bridge's nil-project answer).
        #expect(await service.headsSnapshot(projectUUID: nil).count == heads.count)
    }

    @MainActor
    @Test func cadenceGatesRepeatTicksButTurnBoundaryForces() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)

        await service.tick(sessions: [session])
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        let first = await service.store.heads(projectUUID: projectUUID)[key]

        // A new edit, but the cadence window hasn't elapsed ⇒ the plain tick skips it.
        try f.write("work.txt", "edited again\n", in: f.sessionWT)
        await service.tick(sessions: [session])
        #expect(await service.store.heads(projectUUID: projectUUID)[key] == first)

        // A turn boundary always snapshots (D8) — tickSession forces the capture.
        await service.tickSession(session)
        let second = await service.store.heads(projectUUID: projectUUID)[key]
        #expect(second != first)
        #expect(second?.snapshotSeq == (first?.snapshotSeq ?? 0) + 1)
    }

    @MainActor
    @Test func nodeSettingsReconfigureTheLiveSnapshotCadence() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        let first = await service.store.heads(projectUUID: projectUUID)[key]

        service.updateSnapshotInterval(45)
        #expect(service.snapshotInterval == 45)
        try f.write("work.txt", "settings-driven cadence\n", in: f.sessionWT)
        await service.tick(sessions: [session], now: startedAt.addingTimeInterval(30))
        #expect(await service.store.heads(projectUUID: projectUUID)[key] == first)

        await service.tick(sessions: [session], now: startedAt.addingTimeInterval(46))
        #expect(await service.store.heads(projectUUID: projectUUID)[key] != first)
    }

    @MainActor
    @Test func localOnlyProjectDetectedAndProducesWholeGraphChain() async throws {
        let f = try await makeFixture()  // no origin remote ⇒ localOnly (D9)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tick(sessions: [session])

        let baseKey = HydrangeaStreamKey(projectUUID: projectUUID, stream: .history, sessionID: nil)
        let head = try #require(await service.store.heads(projectUUID: projectUUID)[baseKey])
        let manifest = try #require(
            try await service.store.manifest(id: head.manifestID, projectUUID: projectUUID))
        #expect(manifest.project.localOnly == true)
        // No origin negative ⇒ the pack carries the whole reachable graph (non-empty).
        #expect(!manifest.shards.isEmpty)
    }

    // MARK: - Enrollment (honest inability, §17.6)

    @MainActor
    @Test func shallowCloneIsBlockedNotEnrolled() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // A shallow clone of the fixture repo — the §3 gate must refuse it, with a reason.
        let shallowPath = f.root.appendingPathComponent("shallow").path
        try await f.sh(
            ["clone", "--quiet", "--depth", "1", "file://\(f.repo)", shallowPath],
            in: f.root.path)

        let service = makeService(f)
        let blocked = HydrangeaService.ProjectInput(
            uuid: UUID(), displayName: "Blocked Project",
            rootPath: shallowPath, defaultBranch: "main")
        #expect(await service.enrollmentState(for: blocked) == .blocked(reason: "shallow clone"))
        let fine = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        #expect(await service.enrollmentState(for: fine) == .enrolled)

        // A blocked project produces nothing on tick.
        let session = HydrangeaService.SessionInput(
            sessionID: "blocked-1", worktreePath: shallowPath, branch: "main", baseSHA: nil,
            project: blocked)
        await service.tick(sessions: [session])
        #expect(await service.store.heads(projectUUID: blocked.uuid).isEmpty)
    }

    // MARK: - Lock-authority succession (§17.3)

    @MainActor
    @Test func appendingToAForeignChainClaimsAuthorityAtTheNextGeneration() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)  // ownerDeviceID: "host-A"
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        _ = service.custody.ensureKey(for: projectUUID)
        let ref = HydrangeaManifest.ProjectRef(uuid: projectUUID)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .lock, sessionID: nil)

        // A chain opened by a device this host is not, and which is not on its mesh — the shape a
        // rotated host identity leaves behind. Its held lock is real state that must survive.
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: "ghost"),
            project: ref, ownerDeviceID: "ghost", generation: 1)
        _ = try await service.lockLedger.append(
            HydrangeaLockEvent(
                kind: .acquired, domainRef: "main", sessionID: "old", deviceID: "ghost",
                paths: ["Sources"]),
            project: ref, ownerDeviceID: "ghost", generation: 1)

        // This host now arbitrates locally (its `remoteAuthority` answered nil, per the node
        // suite) and records a grant. That append is what takes the chain over.
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"), session: SessionID(rawValue: "new"),
                paths: ["Tests"]),
            project: project)

        let head = try #require(await service.store.heads(projectUUID: projectUUID)[chainKey])
        #expect(head.ownerGeneration == 2)
        let manifest = try await service.store.manifest(
            id: head.manifestID, projectUUID: projectUUID)
        #expect(manifest?.ownerDeviceID == "host-A")

        // The cutover is clean, not destructive: the incumbent's held lock is still in the fold
        // (its events are chain ancestors, §10) alongside this host's new one.
        let fold = try #require(await service.lockFold(projectUUID: projectUUID))
        #expect(fold.generation == 2)
        #expect(fold.domains["main"]?.held["Sources"]?.sessionID == "old")
        #expect(fold.domains["main"]?.held["Tests"]?.sessionID == "new")

        // Claimed once, not once per append: a second event rides generation 2 rather than
        // bumping the fence again.
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .released, domain: LockDomain("main"), session: SessionID(rawValue: "new"),
                paths: ["Tests"]),
            project: project)
        #expect(
            await service.store.heads(projectUUID: projectUUID)[chainKey]?.ownerGeneration == 2)
    }

    @MainActor
    @Test func appendingToThisHostsOwnChainDoesNotBumpTheGeneration() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = HydrangeaService.ProjectInput(
            uuid: projectUUID, displayName: "Test Project",
            rootPath: f.repo, defaultBranch: "main")
        _ = service.custody.ensureKey(for: projectUUID)
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .lock, sessionID: nil)

        // Bootstrap through the ordinary path, then append again across a "relaunch" (a second
        // service over the same store, so nothing is memoized).
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"), session: SessionID(rawValue: "s1"),
                paths: ["Sources"]),
            project: project)
        #expect(
            await service.store.heads(projectUUID: projectUUID)[chainKey]?.ownerGeneration == 1)

        let relaunched = makeService(f)
        await relaunched.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"), session: SessionID(rawValue: "s2"),
                paths: ["Tests"]),
            project: project)
        // Same device ⇒ no succession: bumping here would be a self-inflicted fence churn that
        // resets `ledgerSeq` on every launch.
        #expect(
            await relaunched.store.heads(projectUUID: projectUUID)[chainKey]?.ownerGeneration == 1)
    }

    // MARK: - Key custody

    @Test func custodyPersistsAndRecoversViaEscrow() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-custody-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uuid = UUID()

        // Generate + persist; a fresh custody over the same root rereads the same key.
        let custody = HydrangeaKeyCustody(root: root)
        let key = custody.ensureKey(for: uuid)
        #expect(HydrangeaKeyCustody(root: root).key(for: uuid) == key)
        // A mirror never mints: absent key + no escrow ⇒ nil.
        #expect(custody.key(for: UUID()) == nil)

        // Total-device-loss: a custody with no file but a recover closure (the iCloud
        // Keychain stand-in) recovers and re-caches to disk.
        let lostRoot = root.appendingPathComponent("replacement", isDirectory: true)
        let recovered = HydrangeaKeyCustody(
            root: lostRoot, recover: { asked in asked == uuid ? key : nil })
        #expect(recovered.key(for: uuid) == key)
        #expect(HydrangeaKeyCustody(root: lostRoot).key(for: uuid) == key)  // re-cached
    }

    @Test func escrowFailureSurfacesAndRetries() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-custody-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let uuid = UUID()
        final class EscrowBox: @unchecked Sendable {
            var fail = true
            var attempts = 0
        }
        let box = EscrowBox()
        struct EscrowDown: Error {}
        let custody = HydrangeaKeyCustody(
            root: root,
            escrow: { _, _ in
                box.attempts += 1
                if box.fail { throw EscrowDown() }
            })

        _ = custody.ensureKey(for: uuid)
        #expect(custody.escrowPending(for: uuid))  // enrolled anyway; chip says not escrowed
        box.fail = false
        _ = custody.ensureKey(for: uuid)  // retried on next ensure
        #expect(!custody.escrowPending(for: uuid))
        #expect(box.attempts == 2)
    }

    // MARK: - Viewer snapshot (§12)

    /// The Hydrangea Viewer reads `storeSnapshot`, not the raw store — so a real produce pass must
    /// show up in it. This is the regression guard for the viewer having reported "no Copies
    /// stored on this Mac" while the store held thousands of shards.
    @MainActor
    @Test func storeSnapshotReportsWhatWasActuallyProduced() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tickSession(session)

        let snapshot = await service.storeSnapshot(peers: [])
        let project = try #require(snapshot.projects.first { $0.uuid == projectUUID })
        #expect(snapshot.projects.count == 1)
        #expect(!project.usage.isEmpty)
        #expect(project.usage.shardCount > 0)
        #expect(project.usage.manifestCount > 0)
        #expect(project.usage.bytes > 0)
        #expect(!project.keyMissing)
        #expect(snapshot.totalShards == project.usage.shardCount)
        #expect(snapshot.totalBytes == project.usage.bytes)
        // A tick produces the worktree + history streams, so heads back the usage numbers.
        #expect(!project.heads.isEmpty)
        #expect(project.heads.contains { $0.key.stream == .worktreeSnapshot })
    }

    /// An empty store is the *honest* empty state — distinguishable from the old hardcoded one
    /// only because it now moves when the store does (covered above).
    @MainActor
    @Test func storeSnapshotOfEmptyStoreIsEmpty() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let snapshot = await makeService(f).storeSnapshot(peers: [])
        #expect(snapshot.projects.isEmpty)
        #expect(snapshot.blocked.isEmpty)
        #expect(snapshot.totalShards == 0)
        #expect(snapshot.totalBytes == 0)
    }

    /// A repo Hydrangea can't shard is surfaced in the snapshot rather than silently missing —
    /// otherwise the viewer shows an unexplained gap where a project should be (§17.6).
    @MainActor
    @Test func storeSnapshotSurfacesBlockedProjects() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let shallowPath = f.root.appendingPathComponent("shallow").path
        try await f.sh(
            ["clone", "--quiet", "--depth", "1", "file://\(f.repo)", shallowPath],
            in: f.root.path)

        let service = makeService(f)
        let blockedUUID = UUID()
        _ = await service.enrollmentState(
            for: HydrangeaService.ProjectInput(
                uuid: blockedUUID, displayName: "Blocked Project",
                rootPath: shallowPath, defaultBranch: "main"))

        let snapshot = await service.storeSnapshot(peers: [])
        #expect(snapshot.blocked.map(\.uuid) == [blockedUUID])
        #expect(snapshot.blocked.first?.reason == "shallow clone")
    }

    /// Peer rows come from gossip, so a peer that has told us nothing must read as *unknown*
    /// (`reported == false`) rather than as a peer we've confirmed holds nothing — the viewer
    /// keys its "No Copies reported yet" wording (and its neutral tint) off exactly this.
    @MainActor
    @Test func storeSnapshotMarksSilentPeersUnreported() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tickSession(session)

        let snapshot = await service.storeSnapshot(peers: ["host-B"])
        let peer = try #require(snapshot.peers.first)
        #expect(peer.deviceID == "host-B")
        #expect(!peer.reported)
        #expect(peer.caughtUp == 0)
        #expect(peer.behind > 0)  // it covers none of the chains we hold
    }

    @Test func derivedLegacyUUIDIsStableAndWellFormed() {
        let a = HydrangeaService.derivedUUID(fromLegacyID: "legacy-project-id")
        let b = HydrangeaService.derivedUUID(fromLegacyID: "legacy-project-id")
        let c = HydrangeaService.derivedUUID(fromLegacyID: "other-project")
        #expect(a == b)
        #expect(a != c)
        // RFC 4122 version/variant bits so the value round-trips as a real UUID everywhere.
        #expect(a.uuidString.split(separator: "-")[2].first == "4")
    }

    // MARK: - Archive-time retirement (§7.4)

    /// `retireSession` is the seam the app's archive path calls. It must drop the anchor refs
    /// at the caller-supplied path AND forget the session's cadence bookkeeping, which is keyed
    /// by raw session ID and otherwise never pruned.
    @MainActor
    @Test func retireDropsAnchorRefsAndClearsPerSessionCadenceState() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        let first = await service.store.heads(projectUUID: projectUUID)[key]
        #expect(first != nil)
        let anchored = try await f.git.run(
            ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/wt"], in: f.sessionWT)
        #expect(anchored.ok)  // precondition: the refs this retire must reclaim exist

        await service.retireSession("svc-1", repoPath: f.sessionWT)

        for leaf in ["wt", "idx"] {
            let after = try await f.git.run(
                ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/\(leaf)"],
                in: f.sessionWT)
            #expect(after.ok == false)
        }
        // Cadence state forgotten: a plain tick at the SAME `now` that was just gated by the
        // cadence window now captures immediately, because `lastTicked` no longer has an entry.
        try f.write("work.txt", "edited after the retire\n", in: f.sessionWT)
        await service.tick(sessions: [session], now: startedAt)
        let second = await service.store.heads(projectUUID: projectUUID)[key]
        #expect(second != first)
    }

    /// A produce already in flight when the retire lands must not undo it. The abort arm used to
    /// record a no-op and fall through to `cadences[sessionID] = cadence`, which put the session
    /// straight back in the wheel a moment after `retireSession` took it out — and nothing would
    /// ever have removed it again, because the chat is archived and no further tick reaches it.
    @MainActor
    @Test func aRetireDuringAnInFlightProduceLeavesNoCadenceEntry() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let arm = f.root.appendingPathComponent("arm").path
        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = f.root.appendingPathComponent("git-shim.sh").path
        // Parks the first `commit-tree` AFTER the test arms it, so the warm-up tick below runs
        // to completion and only the second capture straddles the retire.
        try Data(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "commit-tree" ] && [ -e "\(arm)" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """.utf8
        ).write(to: URL(fileURLWithPath: shim))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim)

        let service = HydrangeaService(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim), ownerDeviceID: { "host-A" })
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        #expect(await service.hasCadenceEntry(sessionID: "svc-1"))  // in the wheel

        _ = FileManager.default.createFile(atPath: arm, contents: Data())
        try f.write("work.txt", "more uncommitted work\n", in: f.sessionWT)
        let straggler = Task { @MainActor in
            await service.tick(sessions: [session], now: startedAt.addingTimeInterval(3600))
        }
        while !FileManager.default.fileExists(atPath: parked) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await service.retireSession("svc-1", repoPath: f.sessionWT)
        #expect(await service.hasCadenceEntry(sessionID: "svc-1") == false)

        _ = FileManager.default.createFile(atPath: release, contents: Data())
        await straggler.value
        // The straggler saw `.abortedSessionRetired` and wrote nothing back.
        #expect(await service.hasCadenceEntry(sessionID: "svc-1") == false)
    }

    /// The window *before* the worktree capture even starts. `produce` ships the session-branch
    /// history first (the D1 coupling), and that packs and shards — long enough for a retire to
    /// land inside it. A baseline read at `snapshotWorktree`'s own entry would already include
    /// that retire and the capture would sail through every epoch check, re-anchoring a chat being
    /// put away; the baseline belongs at `produce`'s entry instead.
    @MainActor
    @Test func aRetireDuringTheHistoryCaptureStopsTheWorktreePass() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let arm = f.root.appendingPathComponent("arm").path
        let parked = f.root.appendingPathComponent("parked").path
        let release = f.root.appendingPathComponent("release").path
        let shim = f.root.appendingPathComponent("git-shim.sh").path
        // Parks the first armed `pack-objects`. With the branch tip moved below, that is the
        // *history* pack — `snapshotHistory` runs before `snapshotWorktree` ever gets a turn.
        try Data(
            """
            #!/bin/sh
            for a in "$@"; do
              if [ "$a" = "pack-objects" ] && [ -e "\(arm)" ] && [ ! -e "\(parked)" ]; then
                : > "\(parked)"
                while [ ! -e "\(release)" ]; do sleep 0.02; done
              fi
            done
            exec git "$@"
            """.utf8
        ).write(to: URL(fileURLWithPath: shim))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim)

        let service = HydrangeaService(
            root: f.hydrangeaRoot, git: GitRunner(executable: shim), ownerDeviceID: { "host-A" })
        let session = try await makeSession(f)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await service.tick(sessions: [session], now: startedAt)
        let anchored = try await f.git.run(
            ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/wt"], in: f.sessionWT)
        #expect(anchored.ok)  // precondition: the warm-up pass anchored

        // Move the tip so the second pass has history to ship, and leave the worktree dirty so it
        // has a snapshot to take as well.
        try f.write("shipped.txt", "committed work\n", in: f.sessionWT)
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "-m", "move the tip"], in: f.sessionWT)
        try f.write("work.txt", "more uncommitted work\n", in: f.sessionWT)

        _ = FileManager.default.createFile(atPath: arm, contents: Data())
        let straggler = Task { @MainActor in
            await service.tick(sessions: [session], now: startedAt.addingTimeInterval(3600))
        }
        while !FileManager.default.fileExists(atPath: parked) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // Parked inside the history pack — the worktree capture has not begun.
        await service.retireSession("svc-1", repoPath: f.sessionWT)
        _ = FileManager.default.createFile(atPath: release, contents: Data())
        await straggler.value

        for leaf in ["wt", "idx"] {
            let after = try await f.git.run(
                ["rev-parse", "--verify", "--quiet", "refs/nucleic/carbon/svc-1/\(leaf)"],
                in: f.sessionWT)
            #expect(after.ok == false)  // not re-anchored by the straggling capture
        }
        #expect(await service.hasCadenceEntry(sessionID: "svc-1") == false)
    }

    /// Retiring a session that never produced must not throw or wedge the service.
    @MainActor
    @Test func retireOfAnUnknownSessionIsHarmless() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)

        await service.retireSession("never-seen", repoPath: f.repo)
        await service.retireSession("never-seen", repoPath: f.repo)

        // The service is still live and still produces for a real session.
        await service.tick(sessions: [session])
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "svc-1")
        #expect(await service.store.heads(projectUUID: projectUUID)[key] != nil)
    }

    // MARK: - Stage 2a checkpoint transaction on the produce path (§10)

    private func worktreeKey(_ sessionID: String) -> HydrangeaStreamKey {
        HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: sessionID)
    }

    private func retentionLedgerURL(_ f: Fixture) -> URL {
        f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("retention-roots.json")
    }

    private func headsURL(_ f: Fixture) -> URL {
        f.hydrangeaRoot.appendingPathComponent(projectUUID.uuidString)
            .appendingPathComponent("heads.json")
    }

    /// What the produce path now routes the worktree stream through: every head it writes carries
    /// an assertion the mesh can read, and the streams Stage 2a does not checkpoint keep saying
    /// nothing — which is the *maximal* reading, "unknown", and never the empty one.
    @MainActor
    @Test func tickedWorktreeHeadsCarryRetentionAndOtherStreamsDoNot() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let plain = try await makeSession(f)
        let native = f.root.appendingPathComponent("native.jsonl")
        try Data("line-1\n".utf8).write(to: native)
        let session = HydrangeaService.SessionInput(
            sessionID: plain.sessionID, worktreePath: plain.worktreePath, branch: plain.branch,
            baseSHA: plain.baseSHA, project: plain.project, nativeTranscriptURL: native,
            backendSessionID: "backend-1")
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .acquired, domain: LockDomain("main"),
                session: SessionID(rawValue: "svc-1"), paths: ["Sources"]),
            project: session.project)
        let firstTick = Date(timeIntervalSince1970: 1_800_000_000)
        await service.tick(sessions: [session], now: firstTick)

        let heads = await service.store.heads(projectUUID: projectUUID)
        let head = try #require(heads[worktreeKey("svc-1")])
        #expect(head.retention?.v == HydrangeaHeadRetention.version)
        #expect(head.retention?.retainedRestoreRoots.isEmpty == true)
        for key in heads.keys where key.stream != .worktreeSnapshot {
            #expect(heads[key]?.retention == nil)
        }
        // The ledger is adopted on the way through, so the next pass never has to guess.
        #expect(FileManager.default.fileExists(atPath: retentionLedgerURL(f).path))
        let firstLedger = try #require(
            try await service.store.reconcileRetentionLedger(project: projectUUID))
        #expect(firstLedger.streams.map(\.key) == [worktreeKey("svc-1")])
        #expect(firstLedger.streams.allSatisfy { !$0.legacyWriterGap })

        // Move every non-worktree stream and run a second complete service pass. None may acquire
        // a page or a synthetic explicit-empty assertion merely because the worktree has a ledger.
        try await f.sh(["add", "-A"], in: f.sessionWT)
        try await f.sh(["commit", "-m", "advance history"], in: f.sessionWT)
        try f.write("after.txt", "second worktree capture\n", in: f.sessionWT)
        try Data("line-1\nline-2\n".utf8).write(to: native)
        await service.appendLockEvent(
            HydrangeaLockLedgerRecord(
                kind: .released, domain: LockDomain("main"),
                session: SessionID(rawValue: "svc-1"), paths: ["Sources"]),
            project: session.project)
        await service.tick(sessions: [session], now: firstTick.addingTimeInterval(3600))

        let secondHeads = await service.store.heads(projectUUID: projectUUID)
        for key in secondHeads.keys where key.stream != .worktreeSnapshot {
            #expect(secondHeads[key]?.retention == nil)
        }
        let secondLedger = try #require(
            try await service.store.reconcileRetentionLedger(project: projectUUID))
        #expect(secondLedger.streams.map(\.key) == [worktreeKey("svc-1")])
        #expect(secondLedger.streams.allSatisfy { !$0.legacyWriterGap })
    }

    /// The produce path's half of the mirror contract: when a tick checkpoints, the head it
    /// announces *names* the segment it just cut loose, and every head after it keeps naming it.
    /// The announcement is the only channel a mirror has — it never runs this seam — so a pin
    /// that stayed local would leave every other member free to reclaim a restore point this one
    /// is deliberately holding.
    @MainActor
    @Test func aCheckpointedTickAdvertisesTheSeveredRootOnEveryHeadAfterIt() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tick(sessions: [session])
        let wtKey = worktreeKey("svc-1")
        let firstID = try #require(
            await service.store.heads(projectUUID: projectUUID)[wtKey]?.manifestID)

        // Plant the shape a build predating the vocabulary leaves behind — a head that asserts
        // nothing, and no ledger — because an unknown chain is what forces the next tick to cut a
        // checkpoint, and a checkpoint is what severs a segment in the first place.
        let planted = try JSONDecoder()
            .decode([HydrangeaHead].self, from: Data(contentsOf: headsURL(f)))
            .map { head -> HydrangeaHead in
                guard head.key == wtKey else { return head }
                return HydrangeaHead(
                    key: head.key, manifestID: head.manifestID,
                    ownerGeneration: head.ownerGeneration, snapshotSeq: head.snapshotSeq,
                    keyMissing: head.keyMissing, retention: nil)
            }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(planted).write(to: headsURL(f), options: .atomic)
        try FileManager.default.removeItem(at: retentionLedgerURL(f))

        // A live service caches both files, so the planted state is only visible to a fresh one —
        // which is also the honest fixture: this is what a restart onto an older store looks like.
        let restarted = makeService(f)
        try f.write("work.txt", "edited after the downgrade\n", in: f.sessionWT)
        await restarted.tickSession(session)
        let checkpoint = try #require(
            await restarted.store.heads(projectUUID: projectUUID)[wtKey])
        #expect(checkpoint.manifestID != firstID)
        #expect(checkpoint.retention?.retainedRestoreRoots.map(\.manifestID) == [firstID])
        #expect(
            checkpoint.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
                == checkpoint.manifestID)

        try f.write("work.txt", "an ordinary edit on the new segment\n", in: f.sessionWT)
        await restarted.tickSession(session)
        let chained = try #require(await restarted.store.heads(projectUUID: projectUUID)[wtKey])
        #expect(chained.manifestID != checkpoint.manifestID)
        #expect(chained.retention?.retainedRestoreRoots.map(\.manifestID) == [firstID])
        #expect(
            chained.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
                == checkpoint.manifestID)
    }

    /// A ledger this member cannot read is not an empty one, so the capture throws rather than
    /// writing a head whose retention never reached disk. `produce` absorbs that exactly as it has
    /// always absorbed a git failure: a quiet no-op tick with ordinary backoff — nothing
    /// announced, no head moved, chain untouched — and the very next turn boundary after the
    /// ledger is readable again captures normally. It backs off; it does not wedge.
    @MainActor
    @Test func anUnreadableRetentionLedgerTicksAsANoOpWithoutAdvancing() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let session = try await makeSession(f)
        await service.tick(sessions: [session])

        let wtKey = worktreeKey("svc-1")
        let before = try #require(await service.store.heads(projectUUID: projectUUID)[wtKey])
        // An unrecognised vocabulary version: readable JSON this member must not interpret.
        try Data(#"{"v":99,"streams":[]}"#.utf8).write(
            to: retentionLedgerURL(f), options: .atomic)

        var announced: [HydrangeaStreamKey] = []
        service.onHeadAdvanced = { announced.append($0.key) }
        try f.write("work.txt", "edited while the ledger is unreadable\n", in: f.sessionWT)
        // A turn boundary, so the cadence gate cannot be mistaken for the reason nothing moved.
        await service.tickSession(session)
        #expect(await service.store.heads(projectUUID: projectUUID)[wtKey] == before)
        #expect(!announced.contains(wtKey))

        try FileManager.default.removeItem(at: retentionLedgerURL(f))
        await service.tickSession(session)
        let after = try #require(await service.store.heads(projectUUID: projectUUID)[wtKey])
        #expect(after.snapshotSeq == before.snapshotSeq + 1)
        #expect(after.retention?.v == HydrangeaHeadRetention.version)
        #expect(announced.contains(wtKey))
    }

    /// A producing pass that finds the owner identity unresolved skips and counts; it never traps.
    /// The node guards on the provider, but a transports restart can invalidate it between that
    /// guard and the stamp — 0.8.1 (996) trapped there.
    @MainActor
    @Test func unresolvedOwnerSkipsProductionUntilResolved() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let resolver = ProductionOwnerResolver()
        let service = HydrangeaService(root: f.hydrangeaRoot, ownerDeviceID: { resolver.value() })
        let session = try await makeSession(f)

        await service.tick(sessions: [session])
        #expect(await service.store.heads(projectUUID: projectUUID).isEmpty)
        #expect(service.productionSkippedWithoutOwner == 1)
        #expect(service.lastProductionSkip?.entry == "tick")
        #expect(await service.produceBaseHistoryNow(session.project) == nil)
        #expect(service.productionSkippedWithoutOwner == 2)

        resolver.install("host-A")
        await service.tickSession(session)
        #expect(!(await service.store.heads(projectUUID: projectUUID)).isEmpty)
        #expect(service.productionSkippedWithoutOwner == 2)
    }
}

/// A thread-safe owner-device seam a test can leave unresolved and resolve mid-test.
private final class ProductionOwnerResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?
    func value() -> String? { lock.withLock { id } }
    func install(_ id: String) { lock.withLock { self.id = id } }
}

import Foundation
import Testing

@testable import NucleicCore
// The engine's cache-GC helpers are module-internal to the SDK target it moved to (C1 W5 move).
@testable import HydrangeaWorkspacesDarwin

/// Policy-layer coverage for container disk reclamation: a chat's throwaway `linux_container`
/// boxes must die with the chat, and long-idle ones must be reclaimed while the app runs rather
/// than surviving until the next launch (which is what let rootfs clones pile up unboundedly).
@Suite(.serialized) struct ContainerReclamationTests {
    private static let liveSession = SessionID(rawValue: "abcdef12-3456-7890-aaaa-bbbbbbbbbbbb")
    private static let deadSession = SessionID(rawValue: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")

    private static func spec(_ name: String) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "test", mounts: [], workdir: "/work", env: [:],
            idleTimeout: 3_600, agentHomeStaging: "/staging", agentHomeWritable: "/home",
            role: WorkspaceNaming.nucleic.containerRole(ofLogicalName: name))
    }

    /// Start `name` and immediately end its turn, leaving it idle-but-known — the state a scratch
    /// box sits in between agent commands.
    private static func warm(_ manager: ContainerManager, _ name: String) async throws {
        _ = try await manager.ensureRunning(spec(name))
        await manager.finished(name: name)
    }

    /// Archiving or deleting a chat used to remove only its `nucleic-<short>` sandbox, leaving every
    /// `linux_container` box it had created on disk forever — and agents are told to run builds in
    /// those, so they're where the gigabytes are.
    @Test func teardownRemovesTheChatsScratchBoxes() async throws {
        let engine = ReclamationTestEngine()
        let manager = NucleicWorkspaceHost().containerManager(adapting: engine)
        let sandbox = ContainerManager.containerName(for: Self.liveSession)
        let scratchA = ContainerManager.agentContainerPrefix(for: Self.liveSession) + "build"
        let scratchB = ContainerManager.agentContainerPrefix(for: Self.liveSession) + "test"
        let otherChat = ContainerManager.agentContainerPrefix(for: Self.deadSession) + "build"
        for name in [sandbox, scratchA, scratchB, otherChat] {
            try await Self.warm(manager, name)
        }

        #expect(await manager.teardown(Self.liveSession) == nil)

        #expect(await engine.removedNames() == [otherChat: 0, sandbox: 1, scratchA: 1, scratchB: 1])
    }

    /// A dead chat's boxes go whatever the retention window says: nothing can reference them again.
    /// A live chat's are kept — until they've been quiet longer than the scratch retention.
    @Test func reclaimDropsDeadChatsScratchBoxesAndKeepsFreshOnes() async throws {
        let engine = ReclamationTestEngine()
        let manager = NucleicWorkspaceHost().containerManager(adapting: engine)
        let liveScratch = ContainerManager.agentContainerPrefix(for: Self.liveSession) + "build"
        let deadScratch = ContainerManager.agentContainerPrefix(for: Self.deadSession) + "build"
        try await Self.warm(manager, liveScratch)
        try await Self.warm(manager, deadScratch)

        // A retention long enough that nothing is stale yet.
        await manager.reclaimIdleClones(
            keepSessions: [Self.liveSession], scratchIdleRetention: 3_600)
        #expect(await engine.removedNames() == [liveScratch: 0, deadScratch: 1])

        // Retention 0: every box with no turn in flight is past its window.
        await manager.reclaimIdleClones(keepSessions: [Self.liveSession], scratchIdleRetention: 0)
        #expect(await engine.removedNames() == [liveScratch: 1, deadScratch: 1])
    }

    /// "Never" for scratch retention keeps a live chat's boxes indefinitely — but still collects
    /// the ones whose chat is gone, which is residue rather than a retention decision.
    @Test func nilScratchRetentionKeepsLiveChatsBoxes() async throws {
        let engine = ReclamationTestEngine()
        let manager = NucleicWorkspaceHost().containerManager(adapting: engine)
        let liveScratch = ContainerManager.agentContainerPrefix(for: Self.liveSession) + "build"
        let deadScratch = ContainerManager.agentContainerPrefix(for: Self.deadSession) + "build"
        try await Self.warm(manager, liveScratch)
        try await Self.warm(manager, deadScratch)

        await manager.reclaimIdleClones(
            keepSessions: [Self.liveSession], scratchIdleRetention: nil)

        #expect(await engine.removedNames() == [liveScratch: 0, deadScratch: 1])
    }

    /// A chat in a **background wait** (it armed a monitor and ended the turn) has no turn in
    /// flight, so an idle sweep sees its boxes as reclaimable. Pinning is what stops it — the
    /// `nucleic_monitor` container hold must not regress into "your build box vanished mid-watch".
    @Test func pinnedScratchBoxSurvivesTheIdleSweep() async throws {
        let engine = ReclamationTestEngine()
        let manager = NucleicWorkspaceHost().containerManager(adapting: engine)
        let scratch = ContainerManager.agentContainerPrefix(for: Self.liveSession) + "build"
        try await Self.warm(manager, ContainerManager.containerName(for: Self.liveSession))
        try await Self.warm(manager, scratch)
        await manager.holdForBackgroundWait(Self.liveSession)

        await manager.reclaimIdleClones(keepSessions: [Self.liveSession], scratchIdleRetention: 0)
        #expect(await engine.removedNames()[scratch] == 0)

        // Once the watch ends the pin drops and the ordinary window applies again.
        await manager.releaseBackgroundWait(Self.liveSession)
        await manager.reclaimIdleClones(keepSessions: [Self.liveSession], scratchIdleRetention: 0)
        #expect(await engine.removedNames()[scratch] == 1)
    }

    /// The sweep's keep-list is what the engine deletes *by*, so it has to name the kept chats'
    /// sandboxes and every shared control container — dropping one of those would pull the box out
    /// from under whatever control chats are using it — and carry the kept chats' scratch prefixes.
    @Test func reclaimKeepListCoversSandboxesSharedBoxesAndPrefixes() async throws {
        let engine = ReclamationTestEngine()
        let manager = NucleicWorkspaceHost().containerManager(adapting: engine)

        await manager.reclaimIdleClones(
            keepSessions: [Self.liveSession], scratchIdleRetention: nil)

        let sweep = try #require(await engine.lastSweep())
        #expect(sweep.keepNames.contains(ContainerManager.containerName(for: Self.liveSession)))
        #expect(!sweep.keepNames.contains(ContainerManager.containerName(for: Self.deadSession)))
        for shared in ContainerManager.allSharedControlContainerNames {
            #expect(sweep.keepNames.contains(shared))
        }
        #expect(
            sweep.keepPrefixes
                == [ContainerManager.agentContainerPrefix(for: Self.liveSession)])
    }

    /// A container with a turn in flight is kept regardless of its chat's state — the belt to the
    /// engine's own live-container braces.
    @Test func busyContainerIsKeptEvenWhenItsChatIsNotWorthKeeping() async throws {
        let engine = ReclamationTestEngine()
        let manager = NucleicWorkspaceHost().containerManager(adapting: engine)
        let sandbox = ContainerManager.containerName(for: Self.deadSession)
        _ = try await manager.ensureRunning(Self.spec(sandbox))  // no `finished` — still busy

        await manager.reclaimIdleClones(keepSessions: [], scratchIdleRetention: 0)

        let sweep = try #require(await engine.lastSweep())
        #expect(sweep.keepNames.contains(sandbox))
    }

    // MARK: - Keep-list rules

    private static func session(
        _ id: String, project: String = "p", archived: Bool = false, movedTo: String? = nil,
        updated: Date = Date(timeIntervalSince1970: 10_000),
        status: SessionStatus = .awaitingInput, disposition: TurnDisposition? = nil
    ) -> Session {
        Session(
            id: SessionID(rawValue: id), projectID: ProjectID(rawValue: project),
            backend: .claudeCode, title: "t", status: status, transcriptPath: "/tmp/t",
            archived: archived, movedToDeviceID: movedTo, lastTurnDisposition: disposition,
            createdAt: updated, updatedAt: updated)
    }

    /// Launch GC: an archived chat's clone is residue (archiving already tore its container down),
    /// and keeping it re-added it to every subsequent launch's keep-list — which is what made a
    /// single missed teardown permanent.
    @Test func launchKeepListDropsArchivedAndLongDoneChats() {
        let at = Date(timeIntervalSince1970: 10_000)
        let grace = TimeInterval(MacVMSettings.doneReapGraceSeconds)
        let live = Self.session("AAAAAAAA", updated: at)
        let archived = Self.session("BBBBBBBB", archived: true, updated: at)
        let done = Self.session(
            "CCCCCCCC", updated: at, disposition: .completed)
        let summaries = [live, archived, done].map { SessionSummary($0, pendingApprovalCount: 0) }

        // Inside the Done grace nothing is reaped for age — only the archived chat goes.
        #expect(
            AppStore.launchContainerKeepIDs(
                owned: [live, archived, done], summaries: summaries, now: at + grace - 1)
                == [live.id, done.id])
        // Past it, the chat that quit while Done loses its clone too.
        #expect(
            AppStore.launchContainerKeepIDs(
                owned: [live, archived, done], summaries: summaries, now: at + grace)
                == [live.id])
    }

    /// Periodic sweep: quiet chats lose their sandbox clone, but never one that's mid-turn or on
    /// screen — a long turn may not have written an update in hours, and the chat the user is
    /// looking at is the worst possible one to make rebuild.
    @Test func idleKeepListSparesBusyAndOpenChatsButNotQuietOnes() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 10_000)
        let cutoff = Date(timeIntervalSince1970: 5_000)
        let recent = Self.session("AAAAAAAA", updated: new)
        let quiet = Self.session("BBBBBBBB", updated: old)
        let busy = Self.session("CCCCCCCC", updated: old, status: .running)
        let open = Self.session("DDDDDDDD", updated: old)

        let keep = AppStore.idleContainerKeepIDs(
            sessions: [recent, quiet, busy, open], activeProjectIDs: [ProjectID(rawValue: "p")],
            busy: [busy.id], openSessionID: open.id, cutoff: cutoff)

        #expect(keep == [recent.id, busy.id, open.id])
    }

    /// …and the ownership rules, which are what let residue be collected at all: a chat handed to
    /// another Mac, one whose project was archived, and an archived chat are all past reclaiming —
    /// even the archived one, which is deliberately given no idle grace.
    @Test func idleKeepListDropsChatsThisMacNoLongerOwns() {
        let now = Date(timeIntervalSince1970: 10_000)
        let cutoff = Date(timeIntervalSince1970: 5_000)
        let kept = Self.session("AAAAAAAA", updated: now)
        let movedAway = Self.session("BBBBBBBB", movedTo: "other-mac", updated: now)
        let otherProject = Self.session("CCCCCCCC", project: "archived-project", updated: now)
        let archived = Self.session("DDDDDDDD", archived: true, updated: now)

        let keep = AppStore.idleContainerKeepIDs(
            sessions: [kept, movedAway, otherProject, archived],
            activeProjectIDs: [ProjectID(rawValue: "p")], busy: [], openSessionID: nil,
            cutoff: cutoff)

        #expect(keep == [kept.id])
    }

    /// Scratch boxes can pull any image; their rootfs caches must not accumulate forever, but a
    /// project's own image and anything used recently stay, however old.
    @Test func unusedRootfsCachesDropOnlyStaleImagesOutsideTheKeepSet() {
        let now = Date()
        let cutoff = now.addingTimeInterval(-ContainerEngine.unusedImageRetention)
        let stale = now.addingTimeInterval(-30 * 24 * 60 * 60)
        let project = "ghcr.io/acme/app:1"
        let doomed = ContainerEngine.unusedRootfsCaches(
            [
                (ContainerEngine.sanitizeRef(project) + ".ext4", stale),
                (ContainerEngine.sanitizeRef("docker.io/library/swift:6.2") + ".ext4", stale),
                (ContainerEngine.sanitizeRef("mcr.microsoft.com/playwright:v1") + ".ext4", now),
                (ContainerEngine.sanitizeRef("docker.io/library/swift:6.2") + ".ext4.digest", stale),
            ],
            keeping: [project], cutoff: cutoff)

        #expect(doomed == [ContainerEngine.sanitizeRef("docker.io/library/swift:6.2") + ".ext4"])
    }

    /// The image store normalizes references, so a project image configured as `swift` must
    /// still match its store entry `docker.io/library/swift:latest` or its blobs get dropped.
    @Test func storeReferencesMatchTheShortSpellingsCachesAreNamedBy() {
        #expect(ContainerEngine.referenceSpellings("docker.io/library/swift:latest")
            == ["docker.io/library/swift:latest", "swift:latest", "library/swift:latest", "swift",
                "docker.io/library/swift", "library/swift"])
        #expect(ContainerEngine.referenceSpellings("ghcr.io/acme/app:1") == ["ghcr.io/acme/app:1"])
    }

    /// An interrupted repack's temp pack is reclaimed; a fresh one (a writer may still be
    /// appending), real packs, and a linked worktree's `.git` file are left alone.
    @Test func gitTempObjectSweepRemovesOnlyStaleTempFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tmp-sweep-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let gitDir = root.appendingPathComponent(".git")
        let pack = gitDir.appendingPathComponent("objects/pack")
        try fm.createDirectory(at: pack, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-2 * GitTempObjectSweeper.minimumAge)
        func write(_ url: URL, bytes: Int, modified: Date) throws {
            try Data(count: bytes).write(to: url)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        try write(pack.appendingPathComponent("tmp_pack_abc"), bytes: 4_096, modified: old)
        try write(pack.appendingPathComponent("tmp_idx_abc"), bytes: 512, modified: old)
        try write(gitDir.appendingPathComponent("objects/tmp_obj_x"), bytes: 64, modified: old)
        try write(pack.appendingPathComponent("tmp_pack_live"), bytes: 128, modified: Date())
        try write(pack.appendingPathComponent("pack-1.pack"), bytes: 256, modified: old)

        let freed = GitTempObjectSweeper.sweep(gitDir: gitDir)

        #expect(freed == 4_096 + 512 + 64)
        #expect(Set(try fm.contentsOfDirectory(atPath: pack.path)) == ["tmp_pack_live", "pack-1.pack"])
        #expect(!fm.fileExists(atPath: gitDir.appendingPathComponent("objects/tmp_obj_x").path))

        let worktree = root.appendingPathComponent("wt")
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "gitdir: \(gitDir.path)".write(
            to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(GitTempObjectSweeper.sweep(gitDir: worktree.appendingPathComponent(".git")) == 0)
    }
}

/// Records what the policy layer asks of the mechanism. Nothing here boots a VM: the reclamation
/// decisions under test are entirely `ContainerManager`'s.
private actor ReclamationTestEngine: SandboxEngine {
    private enum Unexpected: Error { case call }

    struct Sweep {
        let keepNames: Set<String>
        let keepPrefixes: Set<String>
    }

    private var started: Set<String> = []
    private var removeCounts: [String: Int] = [:]
    private var sweeps: [Sweep] = []

    /// Remove counts for every name that was ever started, so an assertion reads as the full
    /// picture ("this one went, that one didn't") rather than a set that's silently missing a name.
    func removedNames() -> [String: Int] {
        var out: [String: Int] = [:]
        for name in started { out[name] = removeCounts[name] ?? 0 }
        return out
    }

    func lastSweep() -> Sweep? { sweeps.last }

    func ensureRunning(_ spec: ContainerSpec) async throws -> (name: String, hostGateway: String) {
        started.insert(spec.name)
        return (spec.name, "192.168.64.1")
    }

    func exec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int?, gid: Int?, memoryLimitBytes: UInt64?
    ) async throws -> any ProcessHandle {
        throw Unexpected.call
    }

    func runCapturing(
        name: String, argv: [String], env: [String: String], uid: Int, gid: Int
    ) async -> (exitCode: Int32, output: String)? { nil }

    func stop(name: String) async {}
    func restart(name: String) async -> Bool { true }

    func remove(name: String) async -> Bool {
        removeCounts[name, default: 0] += 1
        return true
    }

    func isRunning(_ name: String) async -> Bool { false }
    func containerExists(_ name: String) async -> Bool { started.contains(name) }
    func list() async -> [String] { Array(started) }
    func sampleResourceUsage(name: String) async -> ContainerResourceSample? { nil }
    func currentDownloadProgress() async -> ContainerDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> ContainerEngine.ControlPlaneProbe { .responsive }
    func probeDNS(name: String, hostname: String) async -> SandboxDNSProbe { .responsive }
    func resetNetwork() async {}

    func diagnoseKill(name: String) async -> ContainerKillDiagnosis {
        ContainerKillDiagnosis(containerRunning: false, oomKills: nil, sample: nil)
    }

    func reconcileDisk(keepNames: Set<String>, keepPrefixes: Set<String>) async {
        sweeps.append(Sweep(keepNames: keepNames, keepPrefixes: keepPrefixes))
    }

    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> ImageUpdateStatus { .idle }
    func reclaimMemoryNow() async {}
}

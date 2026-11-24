import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import NucleicCore

/// Live project convergence: the mesh ref lease that serializes merges into one branch across
/// every Mac, asserted through the real integrate path (`integrateOpenSession`).
@Suite("Mesh ref lease", .serialized, .serializedHydrangeaNodeOverride, .hostGitTestTrust)
@MainActor
struct AppStoreMeshRefLeaseTests {
    @Test("lease paths live under .git and never overlap a worktree file")
    func leasePathShape() {
        let path = AppStore.meshRefLeasePath(branch: "main")
        #expect(path == ".git/nucleic/ref-lease/refs/heads/main")
        #expect(AppStore.isMeshRefLeasePath(path))
        #expect(AppStore.isMeshRefLeasePath("./" + path))
        #expect(!AppStore.isMeshRefLeasePath("Sources/main.swift"))
        #expect(!ConflictDetector.pathsOverlap(path, "nucleic/ref-lease/refs/heads/main"))
    }

    @Test("a merge waits for another holder of the branch's lease, then takes and releases it")
    func mergeSerializesOnTheBranchLease() async throws {
        let fixture = try await AppStoreHydrangeaFixture(controlled: true)
        defer { fixture.cleanup() }
        let store = fixture.store
        _ = store.hydrangeaNodeForStart(additionalListeners: [])
        let project = try #require(await store.addProject(
            name: "ref-lease", rootPath: fixture.repo.root, defaultBranch: "main"))
        #expect(project.isNucleicControlled)
        let sessionID = try await store.createSession(in: project, title: "ship it", prompt: "go")
        store.openSessionID = sessionID
        #expect(await hydrangeaEventually {
            await MainActor.run {
                store.summaries.first { $0.id == sessionID }?.status == .awaitingInput
            }
        })
        let worktree = try #require(await store.liveSnapshot(sessionID)?.session.worktreePath)
        try "leased\n".write(
            toFile: (worktree as NSString).appendingPathComponent("leased.txt"),
            atomically: true, encoding: .utf8)

        // Another merger — on this Mac or, through the authority, any other — holds main's lease.
        let lease = AppStore.meshRefLeasePath(branch: "main")
        let other = SessionID(rawValue: "other-merger")
        #expect(await store.lockManager.acquire(
            other, domain: LockDomain("main"), files: [lease]) == .granted)
        let mainBefore = try await fixture.repo.revParse("main")

        let integration = Task { @MainActor in
            await store.integrateOpenSession(strategy: .squash)
        }
        #expect(await hydrangeaEventually { await store.lockManager.isWaiting(sessionID) })
        // Queued on the lease, therefore not merged.
        #expect(try await fixture.repo.revParse("main") == mainBefore)

        await store.lockManager.release(other, paths: [lease])
        guard case .clean = await integration.value else {
            Issue.record("expected the merge to land once the lease was free")
            return
        }
        #expect(try await fixture.repo.revParse("main") != mainBefore)
        // The merge gave the lease back; the next merger is not left queued behind it.
        #expect(!(await store.lockManager.heldPaths(sessionID).contains(lease)))
        #expect(await store.lockManager.acquire(
            other, domain: LockDomain("main"), files: [lease]) == .granted)
    }

    @Test("an uncontrolled project merges without a lease, as before")
    func uncontrolledProjectTakesNoLease() async throws {
        let fixture = try await AppStoreHydrangeaFixture(controlled: false)
        defer { fixture.cleanup() }
        let store = fixture.store
        _ = store.hydrangeaNodeForStart(additionalListeners: [])
        let project = try #require(await store.addProject(
            name: "no-lease", rootPath: fixture.repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "ship it", prompt: "go")
        store.openSessionID = sessionID
        #expect(await hydrangeaEventually {
            await MainActor.run {
                store.summaries.first { $0.id == sessionID }?.status == .awaitingInput
            }
        })
        let worktree = try #require(await store.liveSnapshot(sessionID)?.session.worktreePath)
        try "plain\n".write(
            toFile: (worktree as NSString).appendingPathComponent("plain.txt"),
            atomically: true, encoding: .utf8)
        // A held lease must not matter: outside Nucleic Control nothing locks.
        let lease = AppStore.meshRefLeasePath(branch: "main")
        #expect(await store.lockManager.acquire(
            SessionID(rawValue: "other-merger"), domain: LockDomain("main"),
            files: [lease]) == .granted)
        guard case .clean = await store.integrateOpenSession(strategy: .squash) else {
            Issue.record("expected an uncontrolled merge to land without waiting")
            return
        }
    }
}

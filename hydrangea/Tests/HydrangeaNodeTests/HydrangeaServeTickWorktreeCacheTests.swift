import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// Canary 1033: `serveTick` asked the host for every served session lane's worktree every 2 s
/// (`sessionWorktree`, a main-actor hop on the app: 24-48 per 5 s). The lane service now keeps the
/// answer until the host's `sessionWorktreeGeneration` moves, or 30 s pass, and asks again only
/// then.
@Suite(.serialized) struct HydrangeaServeTickWorktreeCacheTests {
    /// The owner's host, counting how often the lane service asks it for a worktree and offering
    /// (or not) a generation.
    final class CountingHost: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
        private let inner: LaneTestDelegate
        private let lock = NSLock()
        private var asked = 0
        private var generation: UInt64?

        init(inner: LaneTestDelegate, generation: UInt64?) {
            self.inner = inner
            self.generation = generation
        }

        var worktreeAsks: Int { lock.withLock { asked } }
        func bumpGeneration() { lock.withLock { generation = (generation ?? 0) + 1 } }

        var sessionWorktreeGeneration: UInt64? { lock.withLock { generation } }
        func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree? {
            lock.withLock { asked += 1 }
            return await inner.sessionWorktree(id)
        }
        func convergenceProjects() async -> [HydrangeaConvergenceProject] {
            await inner.convergenceProjects()
        }
        func laneLeaseHolders(_ id: SessionID) async -> Set<String> {
            await inner.laneLeaseHolders(id)
        }
        func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation? {
            await inner.nativeTranscript(id)
        }
    }

    /// The mesh's standby following an owner of our own, whose host is `host`.
    private func ownerServing(
        mesh: LaneTestMesh, host: CountingHost
    ) async throws -> HydrangeaNodeLanes {
        let held = LaneTestMesh.key
        let transcript = mesh.transcript
        let link = mesh.link
        let root = URL(fileURLWithPath: (mesh.container as NSString)
            .appendingPathComponent("owner-counted-convergence"))
        var environment = HydrangeaNodeLanesEnvironment(
            clock: mesh.clock.nodeClock, delegate: host,
            localDeviceID: { LaneTestMesh.ownerID },
            standbyDeviceID: { LaneTestMesh.standbyID },
            laneKey: { _, _ in held },
            root: root,
            connectedPeerIDs: { [LaneTestMesh.standbyID] },
            sendFollow: { _, _ in false },
            sendAck: { _, _ in false },
            installFrameHandler: { _ in 1 },
            log: { _ in })
        environment.transcriptEvents = { _, seq in await transcript.after(seq) }
        let owner = HydrangeaNodeLanes(environment: environment)
        await link.connect(owner: owner, standby: mesh.standby)

        // The standby follows; the owner then serves the session's lane.
        for _ in 0..<6 {
            await owner.tick()
            await mesh.standby.tick()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await owner.servedStats(LaneTestMesh.subject) != nil, "the owner serves no lane")
        return owner
    }

    /// One virtual `seconds`, then a tick of the owner and of the standby that follows it.
    private func tick(_ owner: HydrangeaNodeLanes, _ mesh: LaneTestMesh, after seconds: Double) async {
        mesh.clock.advance(by: .milliseconds(Int64(seconds * 1000)))
        await owner.tick()
        await mesh.standby.tick()
    }

    @Test func manyServeTicksWithUnchangedFactsAskTheHostAtMostOnce() async throws {
        let mesh = try await LaneTestMesh.make()
        defer { mesh.cleanup() }
        let host = CountingHost(inner: mesh.ownerDelegate, generation: 1)
        let owner = try await ownerServing(mesh: mesh, host: host)
        let cache = await owner.sessionWorktreeCache

        // Past the scan interval each time, so every tick validates the lane; 8 × 2.5 s stays
        // inside the cache's 30 s bound.
        await tick(owner, mesh, after: 2.5)
        let askedBefore = host.worktreeAsks
        let fetchesBefore = cache.fetches
        let hitsBefore = cache.hits
        for _ in 0..<8 { await tick(owner, mesh, after: 2.5) }

        #expect(host.worktreeAsks - askedBefore <= 1, "serveTick kept hopping to the host")
        #expect(cache.fetches - fetchesBefore <= 1)
        #expect(cache.hits - hitsBefore >= 7, "the validations were not answered from the cache")
        #expect(await owner.servedStats(LaneTestMesh.subject) != nil, "the lane ended")
    }

    @Test func aMovedGenerationRefreshesTheFactsOnce() async throws {
        let mesh = try await LaneTestMesh.make()
        defer { mesh.cleanup() }
        let host = CountingHost(inner: mesh.ownerDelegate, generation: 1)
        let owner = try await ownerServing(mesh: mesh, host: host)
        await tick(owner, mesh, after: 2.5)

        let before = host.worktreeAsks
        host.bumpGeneration()
        for _ in 0..<4 { await tick(owner, mesh, after: 2.5) }
        #expect(host.worktreeAsks - before == 1)

        // And a changed fact is seen on that refresh: the session left its worktree, so the lane
        // ends (`sessionGone`) at the first validation after the bump.
        mesh.ownerDelegate.setWorktree(nil, for: LaneTestMesh.session)
        await tick(owner, mesh, after: 2.5)
        #expect(await owner.servedStats(LaneTestMesh.subject) != nil,
            "an unchanged generation served a stale worktree, as designed")
        host.bumpGeneration()
        await tick(owner, mesh, after: 2.5)
        #expect(await owner.servedStats(LaneTestMesh.subject) == nil, "the change was not seen")
    }

    /// A host that misses a bump self-heals: nothing is served for longer than the cache's bound.
    @Test func anEntryIsRefreshedAfterItsMaxAgeWhateverTheGenerationSays() async throws {
        let mesh = try await LaneTestMesh.make()
        defer { mesh.cleanup() }
        let host = CountingHost(inner: mesh.ownerDelegate, generation: 7)
        let owner = try await ownerServing(mesh: mesh, host: host)
        await tick(owner, mesh, after: 2.5)

        let before = host.worktreeAsks
        await tick(owner, mesh, after: HydrangeaSessionWorktreeCache.maxAge + 1)
        #expect(host.worktreeAsks - before == 1)
    }

    /// A host with no generation to offer is asked every time, as before.
    @Test func aHostWithNoGenerationIsNeverCached() async throws {
        let mesh = try await LaneTestMesh.make()
        defer { mesh.cleanup() }
        let host = CountingHost(inner: mesh.ownerDelegate, generation: nil)
        let owner = try await ownerServing(mesh: mesh, host: host)
        await tick(owner, mesh, after: 2.5)

        let before = host.worktreeAsks
        for _ in 0..<6 { await tick(owner, mesh, after: 2.5) }
        #expect(host.worktreeAsks - before == 6)
        let hits = await owner.sessionWorktreeCache.hits
        #expect(hits == 0)
    }
}

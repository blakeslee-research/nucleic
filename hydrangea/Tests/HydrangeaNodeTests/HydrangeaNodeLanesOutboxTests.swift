import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// Memory brief F (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md, M1/M2): every lane frame is
/// admitted on the follower's outbound byte budget before it is produced. A follower whose link
/// is slow parks (it produces nothing) and is caught up from the ring once its bytes are written;
/// one that falls behind the ring is reset explicitly; a re-attach drops what the old outbox
/// still held. These drive a served root lane on a virtual clock, with followers whose "link"
/// charges the budget the way a connection's write backlog does and writes only when drained.
@Suite(.serialized) struct HydrangeaNodeLanesOutboxTests {
    static let ownerID = "owner-mac"
    static let projectUUID = UUID(uuidString: "6B1A2C3D-0000-4000-8000-00000000F00F")!
    static let subject = LaneSubject.projectRoot(projectUUID: projectUUID, writerDeviceID: ownerID)
    static let MiB = 1024 * 1024

    /// The owner of one root lane (a git checkout) on a virtual clock, with its own budget.
    struct Owner {
        let lanes: HydrangeaNodeLanes
        let clock: HydrangeaDrillVirtualClock
        let budget: OutboundByteBudget
        let worktree: String
        let container: String

        static func make(
            budget: OutboundByteBudget, ringBytes: Int, files: [String: Data] = [:]
        ) async throws -> Owner {
            let container = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("lane-outbox-\(UUID().uuidString)")
            let worktree = (container as NSString).appendingPathComponent("root")
            try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
            try await GitRunner().checked(["init", "-q", "-b", "main"], in: worktree)
            var all = files
            all["README.md"] = Data("# outbox\n".utf8)
            for (path, data) in all {
                try data.write(to: URL(fileURLWithPath: worktree).appendingPathComponent(path))
            }
            let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
            let delegate = LaneTestDelegate()
            delegate.setProjects([HydrangeaConvergenceProject(
                projectID: "p", name: "Project", projectUUID: projectUUID, rootPath: worktree)])
            let key = LaneTestMesh.key
            var environment = HydrangeaNodeLanesEnvironment(
                clock: clock.nodeClock, delegate: delegate,
                localDeviceID: { HydrangeaNodeLanesOutboxTests.ownerID },
                standbyDeviceID: { nil },
                laneKey: { _, _ in key },
                root: URL(fileURLWithPath: (container as NSString).appendingPathComponent("state")),
                connectedPeerIDs: { [] },
                sendFollow: { _, _ in false },
                sendAck: { _, _ in false },
                installFrameHandler: { $0 ?? 1 },
                log: { _ in })
            environment.outboundBudget = budget
            environment.ringBytes = ringBytes
            return Owner(
                lanes: HydrangeaNodeLanes(environment: environment), clock: clock, budget: budget,
                worktree: worktree, container: container)
        }

        func write(_ path: String, _ data: Data) throws {
            try data.write(to: URL(fileURLWithPath: worktree).appendingPathComponent(path))
        }

        /// Lets the scan pick the tree up: without a watcher the owner lists it every 2 s.
        func scan() async {
            clock.advance(by: .seconds(2))
            await lanes.tick()
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: container) }
    }

    /// A follower at the end of a link that holds whatever it was handed until `drain` writes
    /// it: each frame handed over is charged to the peer's account as in flight (what a
    /// connection's `OutboundBacklog.enqueued` does), and released when written. Frames are
    /// applied to a real replica in order, and its acks and re-attaches go back to the owner.
    actor Follower {
        let peer: String
        let owner: HydrangeaNodeLanes
        let account: OutboundByteAccount
        let replica: LaneReplica
        private let sealer = LaneSealer(key: LaneTestMesh.key)
        private var link: [(frame: LaneFrame, size: Int)] = []
        private var credit = 0
        private(set) var applied: [LaneFrame] = []
        private(set) var resets = 0
        private(set) var attaches = 0
        private(set) var violations: [String] = []
        private var lastFrameSeq: UInt64 = 0
        private var lastCursor: LaneCursor?

        init(peer: String, owner: Owner) {
            self.peer = peer
            self.owner = owner.lanes
            account = owner.budget.account(peer: peer)
            let root = URL(fileURLWithPath: owner.container).appendingPathComponent("follower-\(peer)")
            replica = LaneReplica(
                subject: HydrangeaNodeLanesOutboxTests.subject,
                treeRoot: root.appendingPathComponent("tree"),
                stateRoot: root.appendingPathComponent("state"),
                cache: LaneChunkCache(directory: root.appendingPathComponent("chunks")))
        }

        var queuedOnLink: Int { link.count }

        func accept(_ frame: LaneFrame) -> Bool {
            let size = (frame.sealedOps?.count ?? 0) + (frame.traceTail?.count ?? 0) + 1024
            account.addInFlight(size)
            link.append((frame, size))
            return true
        }

        func attach() async {
            attaches += 1
            await owner.serve(
                LaneFollowRequest(subject: HydrangeaNodeLanesOutboxTests.subject, cursor: replica.cursor),
                from: SyncLanePeer(deviceID: peer, grantedScope: .control),
                sink: { [weak self] frame in await self?.accept(frame) ?? false })
        }

        /// Writes `bytes` more of the link (a link's bandwidth: what does not fit waits for the
        /// next drain), applying each frame written.
        func drain(bytes: Int) async {
            credit = bytes == .max ? .max : credit + bytes
            while let next = link.first, next.size <= credit {
                link.removeFirst()
                if credit != .max { credit -= next.size }
                account.removeInFlight(next.size)
                await apply(next.frame)
            }
        }

        private func apply(_ frame: LaneFrame) async {
            if frame.end == nil {
                // Numbering continues across re-attaches: whatever a superseded outbox dropped
                // leaves a gap, never a step back.
                if frame.frameSeq <= lastFrameSeq {
                    violations.append("frame \(frame.frameSeq) after \(lastFrameSeq)")
                }
                lastFrameSeq = max(lastFrameSeq, frame.frameSeq)
            }
            if frame.reset != nil { resets += 1 }
            applied.append(frame)
            let receipt = replica.receive(frame, sealer: sealer)
            if let cursor = replica.cursor, let last = lastCursor, cursor.epoch == last.epoch,
                cursor.opSeq < last.opSeq
            {
                violations.append("applied op \(cursor.opSeq) after \(last.opSeq)")
            }
            if let cursor = replica.cursor { lastCursor = cursor }
            if let ack = receipt.ack {
                await owner.receiveAck(ack, from: SyncLanePeer(deviceID: peer, grantedScope: .control))
            }
            if receipt.reattach {
                if receipt.resetRequired { replica.dropCursor() }
                await attach()
            }
        }

        func converged(with treeID: String?) -> Bool { treeID != nil && replica.treeID == treeID }
    }

    /// Distinct bytes per seed (no two chunks alike, so nothing dedupes away).
    static func blob(_ seed: Int, bytes: Int) -> Data {
        var state = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        var words = [UInt64](repeating: 0, count: bytes / 8)
        for index in words.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[index] = state
        }
        return words.withUnsafeBytes { Data($0) }
    }

    /// Lets the drains, acks and budget grants in flight run.
    static func settle() async {
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    static func drainUntilConverged(
        _ owner: Owner, _ followers: [Follower], rounds: Int = 400
    ) async -> Bool {
        for _ in 0..<rounds {
            for follower in followers { await follower.drain(bytes: .max) }
            await settle()
            let tree = await owner.lanes.servedTreeID(subject)
            var all = true
            for follower in followers where !(await follower.converged(with: tree)) { all = false }
            if all { return true }
            owner.clock.advance(by: .seconds(1))
            await owner.lanes.tick()
        }
        return false
    }

    @Test func aSlowFollowerStaysUnderItsBudgetInOrderAndIsResetExplicitly() async throws {
        // Production's proportions, scaled down: headroom covers a frame both reserved and in
        // flight at the hand-off; the ring holds about two captures.
        let budget = OutboundByteBudget(
            processLimit: 32 * Self.MiB, peerLimit: 12 * Self.MiB,
            processHeadroom: 9 * Self.MiB, peerHeadroom: 5 * Self.MiB)
        let owner = try await Owner.make(budget: budget, ringBytes: Self.MiB)
        defer { owner.cleanup() }
        let fast = Follower(peer: "fast-mac", owner: owner)
        let slow = Follower(peer: "slow-mac", owner: owner)
        await fast.attach()
        await slow.attach()

        var peerPeaks: [String: Int] = [:]
        for round in 0..<30 {
            try owner.write("capture-\(round).bin", Self.blob(round, bytes: 512 * 1024))
            await owner.scan()
            await fast.drain(bytes: .max)
            // 64 KiB a round against 512 KiB captured: unadmitted, its link would hold ~14 MiB.
            await slow.drain(bytes: 64 * 1024)
            await Self.settle()
            await fast.drain(bytes: .max)
            let snapshot = budget.snapshot()
            for peer in snapshot.peers { peerPeaks[peer.peer ?? "?"] = peer.peakCharged }
            #expect(snapshot.processCharged <= budget.processLimit)
        }
        // While the slow link holds bytes, the slow follower's charge stays under its cap and the
        // fast one is not held back by it.
        #expect(await fast.converged(with: await owner.lanes.servedTreeID(Self.subject)))

        #expect(await Self.drainUntilConverged(owner, [fast, slow]))
        let snapshot = budget.snapshot()
        #expect(snapshot.processPeakCharged <= budget.processLimit)
        for peer in snapshot.peers { #expect(peer.peakCharged <= budget.peerLimit, "\(peer.peer ?? "?")") }
        #expect((peerPeaks["slow-mac"] ?? 0) > 0)
        #expect(snapshot.forcedGrowths == 0)

        #expect(await fast.violations.isEmpty)
        #expect(await slow.violations.isEmpty)
        // The fast follower took its first reset and then every capture as it came; the slow one
        // fell behind the 1 MiB ring and was reset explicitly, not given a hole.
        #expect(await fast.resets == 1)
        #expect(await slow.resets >= 2)
        let stats = try #require(await owner.lanes.servedStats(Self.subject))
        #expect(stats.budgetResets >= 1)
        let lanes = await owner.lanes.stats
        #expect(lanes.outboxParks >= 1)
        #expect(lanes.outboxReadmits >= 1)
        #expect(lanes.outboxRefusals >= lanes.outboxParks)

        // Everything written and nothing produced: the budget is back to zero.
        await Self.settle()
        #expect(await fast.account.charged == 0)
        #expect(await slow.account.charged == 0)
        let outboxes = await owner.lanes.outboxDiagnostics()
        #expect(outboxes.count == 2)
        #expect(outboxes.allSatisfy { $0.reservedBytes == 0 && !$0.parked })
        #expect(outboxes.allSatisfy { $0.peakPendingFrames <= HydrangeaNodeLanes.outboxWindow })
    }

    @Test func theChunksAResetLacksGoOutPacedUnderTheBudget() async throws {
        // A tree already there when the follower attaches: the reset names no bytes, its ack
        // names every chunk, and those are re-read and sent one admitted batch at a time.
        var files: [String: Data] = [:]
        for index in 0..<24 { files["seed-\(index).bin"] = Self.blob(1_000 + index, bytes: 512 * 1024) }
        let budget = OutboundByteBudget(
            processLimit: 64 * Self.MiB, peerLimit: 10 * Self.MiB,
            processHeadroom: 9 * Self.MiB, peerHeadroom: 5 * Self.MiB)
        let owner = try await Owner.make(budget: budget, ringBytes: Self.MiB, files: files)
        defer { owner.cleanup() }
        let follower = Follower(peer: "standby-mac", owner: owner)
        await follower.attach()

        var maxCharged = 0
        for _ in 0..<200 {
            await follower.drain(bytes: Self.MiB)
            await Self.settle()
            maxCharged = max(maxCharged, follower.account.charged)
            if await follower.converged(with: await owner.lanes.servedTreeID(Self.subject)) { break }
            owner.clock.advance(by: .seconds(1))
            await owner.lanes.tick()
        }
        #expect(await Self.drainUntilConverged(owner, [follower]))
        #expect(maxCharged <= budget.peerLimit)
        #expect(budget.snapshot().peer("standby-mac").map { $0.peakCharged <= budget.peerLimit } ?? false)
        #expect(await follower.violations.isEmpty)
        #expect(await follower.resets == 1)
        // 12 MiB of chunks under a 5 MiB bulk allowance: admission refused and re-admitted.
        let lanes = await owner.lanes.stats
        #expect(lanes.outboxParks >= 1)
        #expect(lanes.outboxReadmits >= 1)
        for (path, data) in files {
            #expect(FileManager.default.contents(
                atPath: follower.replica.treeRoot.appendingPathComponent(path).path) == data, "\(path)")
        }
    }

    /// A sink that holds every frame while closed, like a connection above high water.
    actor HeldSink {
        private(set) var frames: [LaneFrame] = []
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func pass(_ frame: LaneFrame) async -> Bool {
            if !open { await withCheckedContinuation { waiters.append($0) } }
            frames.append(frame)
            return true
        }

        func setOpen() {
            open = true
            let parked = waiters
            waiters.removeAll()
            for waiter in parked { waiter.resume() }
        }
    }

    @Test func aReattachDropsWhatTheParkedOutboxHeldAndReleasesItsBytes() async throws {
        let budget = OutboundByteBudget(
            processLimit: 256 * Self.MiB, peerLimit: 64 * Self.MiB,
            processHeadroom: 16 * Self.MiB, peerHeadroom: 8 * Self.MiB)
        let owner = try await Owner.make(budget: budget, ringBytes: 8 * Self.MiB)
        defer { owner.cleanup() }
        let peer = SyncLanePeer(deviceID: "standby-mac", grantedScope: .control)
        let account = budget.account(peer: "standby-mac")

        // The first attach's link holds every frame: its reset goes into the sink, and the
        // captures after it fill the window, then park the follower.
        let held = HeldSink()
        await owner.lanes.serve(
            LaneFollowRequest(subject: Self.subject), from: peer,
            sink: { frame in await held.pass(frame) })
        for round in 0..<8 {
            try owner.write("capture-\(round).bin", Self.blob(round, bytes: 256 * 1024))
            await owner.scan()
        }
        await Self.settle()
        let parked = try #require(await owner.lanes.outboxDiagnostics().first)
        #expect(parked.pendingFrames == HydrangeaNodeLanes.outboxWindow)
        #expect(parked.parked)
        #expect(parked.reservedBytes > 0)
        #expect(account.reservedBytes == parked.reservedBytes)
        let refusedBefore = await owner.lanes.stats.outboxRefusals
        #expect(refusedBefore >= 1)

        // The follower comes back (its stall timer ran out): one outbox, the old one's queued
        // frames dropped and their bytes released; the replay runs through the new one.
        let fresh = HeldSink()
        await fresh.setOpen()
        await owner.lanes.serve(
            LaneFollowRequest(subject: Self.subject), from: peer,
            sink: { frame in await fresh.pass(frame) })
        await Self.settle()
        let stats = await owner.lanes.stats
        #expect(stats.outboxFramesCancelled == HydrangeaNodeLanes.outboxWindow - 1)
        let after = await owner.lanes.outboxDiagnostics()
        #expect(after.count == 1)
        #expect(await fresh.frames.isEmpty == false)
        // Only the frame the old sink still holds keeps its reservation.
        #expect(account.reservedBytes > 0)
        #expect(account.reservedBytes <= LaneFrame.maxSealedOpsBytes + HydrangeaNodeLanes.frameHeaderBytes)

        // The old link lets go: exactly the one frame that was in its sink went out on it.
        await held.setOpen()
        await Self.settle()
        #expect(await held.frames.count == 1)
        #expect(account.reservedBytes == 0)
        #expect(account.charged == 0)
    }

    @Test func aStalledFollowerBacksOffBeforeAttachingAgain() {
        #expect(HydrangeaNodeLanes.stallAllowance(0) == 15)
        #expect(HydrangeaNodeLanes.stallAllowance(1) == 30)
        #expect(HydrangeaNodeLanes.stallAllowance(2) == 60)
        #expect(HydrangeaNodeLanes.stallAllowance(3) == 120)
        #expect(HydrangeaNodeLanes.stallAllowance(9) == 120)
    }

    @Test func theQueueSnapshotFoldsReservedBytesAndParkedOutboxes() {
        let outboxes = [
            HydrangeaLaneOutboxSnapshot(
                lane: "root:AAAAAAAA", peer: "slow", pendingFrames: 4, pendingBytes: 3_000,
                reservedBytes: 7_000, parked: true, admissionsRefused: 3),
            HydrangeaLaneOutboxSnapshot(
                lane: "root:AAAAAAAA", peer: "fast", pendingFrames: 1, pendingBytes: 500,
                reservedBytes: 600),
        ]
        let snapshot = HydrangeaQueueDiagnostics.make(outboxes: outboxes, connections: [])
        #expect(snapshot.laneOutboxReservedBytes == 7_600)
        #expect(snapshot.laneOutboxesParked == 1)
        #expect(snapshot.summary.hasSuffix("outboxReservedBytes=7600 outboxesParked=1"))
    }
}

// MARK: - A peer that is gone (atlas, 2026-10-28)

/// A follower whose connection went while its sink held a frame (a link paused on back-pressure
/// that never drains): the in-sink frame is cancelled and its bytes released when the peer's last
/// connection ends, not when (if ever) the sink returns; the footprint line shows the stuck peer.
extension HydrangeaNodeLanesOutboxTests {
    @Test func aSinkThatNeverReturnsIsCancelledWhenThePeerIsGone() async throws {
        let budget = OutboundByteBudget(
            processLimit: 256 * Self.MiB, peerLimit: 64 * Self.MiB,
            processHeadroom: 16 * Self.MiB, peerHeadroom: 8 * Self.MiB)
        let owner = try await Owner.make(budget: budget, ringBytes: 8 * Self.MiB)
        defer { owner.cleanup() }
        let peer = SyncLanePeer(deviceID: "standby-mac", grantedScope: .control)
        let account = budget.account(peer: "standby-mac")

        // The link never lets go: the reset sits in the sink, the window fills behind it.
        let held = HeldSink()
        await owner.lanes.serve(
            LaneFollowRequest(subject: Self.subject), from: peer,
            sink: { frame in await held.pass(frame) })
        for round in 0..<8 {
            try owner.write("capture-\(round).bin", Self.blob(round, bytes: 256 * 1024))
            await owner.scan()
        }
        await Self.settle()
        let stuck = try #require(await owner.lanes.outboxDiagnostics().first)
        #expect(stuck.pendingFrames == HydrangeaNodeLanes.outboxWindow)
        #expect(stuck.reservedBytes > 0)
        #expect(account.reservedBytes == stuck.reservedBytes)

        // The frame in the sink ages on the lanes' clock; past the no-progress deadline the
        // footprint line names the peer as stalled.
        owner.clock.advance(by: .seconds(121))
        let aged = try #require(await owner.lanes.outboxDiagnostics().first)
        let age = try #require(aged.oldestQueuedAgeMs)
        #expect(age >= 121_000)
        let line = HydrangeaQueueDiagnostics.make(outboxes: [aged], connections: [])
        #expect(line.stalledPeers == 1)
        #expect(line.peerQueueAges == [.init(peer: "standby-mac", oldestQueuedAgeMs: age, stalled: true)])
        #expect(line.summary.hasSuffix(" stalledPeers=1 stalled=[standby-mac:\(age)ms]"))

        // Its last connection ends: every queued frame and the one in the sink are cancelled and
        // their bytes released now, with the sink still holding on.
        let cancelledBefore = await owner.lanes.stats.outboxFramesCancelled
        await owner.lanes.peerGone("standby-mac")
        await Self.settle()
        #expect(account.reservedBytes == 0)
        #expect(account.charged == 0)
        #expect(await owner.lanes.outboxDiagnostics().isEmpty)
        let cancelled = await owner.lanes.stats.outboxFramesCancelled - cancelledBefore
        #expect(cancelled == HydrangeaNodeLanes.outboxWindow)
        #expect(await held.frames.isEmpty)

        // Again, and from the sink-closed path: nothing more to release.
        await owner.lanes.peerGone("standby-mac")
        #expect(await owner.lanes.stats.outboxFramesCancelled - cancelledBefore == cancelled)

        // The stale sink returns late: its frame was released once already, and stays released.
        await held.setOpen()
        await Self.settle()
        #expect(await held.frames.count == 1)
        #expect(account.reservedBytes == 0)
        #expect(account.charged == 0)
        #expect(await owner.lanes.outboxDiagnostics().isEmpty)

        // The peer comes back: its next attach opens a fresh outbox, as any attach does.
        let fresh = HeldSink()
        await fresh.setOpen()
        await owner.lanes.serve(
            LaneFollowRequest(subject: Self.subject), from: peer,
            sink: { frame in await fresh.pass(frame) })
        await Self.settle()
        #expect(await owner.lanes.outboxDiagnostics().count == 1)
        #expect(await fresh.frames.isEmpty == false)
    }

    @Test func aPeerGoneForAnotherPeerLeavesThisOneAlone() async throws {
        let budget = OutboundByteBudget(
            processLimit: 256 * Self.MiB, peerLimit: 64 * Self.MiB,
            processHeadroom: 16 * Self.MiB, peerHeadroom: 8 * Self.MiB)
        let owner = try await Owner.make(budget: budget, ringBytes: 8 * Self.MiB)
        defer { owner.cleanup() }
        let held = HeldSink()
        await owner.lanes.serve(
            LaneFollowRequest(subject: Self.subject),
            from: SyncLanePeer(deviceID: "standby-mac", grantedScope: .control),
            sink: { frame in await held.pass(frame) })
        await Self.settle()
        let before = try #require(await owner.lanes.outboxDiagnostics().first)

        await owner.lanes.peerGone("someone-else")
        let after = try #require(await owner.lanes.outboxDiagnostics().first)
        #expect(after.reservedBytes == before.reservedBytes)
        #expect(after.oldestQueuedAgeMs != nil)
        await held.setOpen()
    }

    @Test func theFootprintLineFlagsAStalledPeerAndLeavesAHealthyLineAlone() {
        let healthy = HydrangeaQueueDiagnostics.make(
            outboxes: [
                HydrangeaLaneOutboxSnapshot(
                    lane: "root:AAAAAAAA", peer: "fast", pendingFrames: 1, pendingBytes: 500,
                    oldestQueuedAgeMs: 1_500)
            ],
            connections: [
                ConnectionBacklogSnapshot(
                    peer: "aa11 (lan)", backlogBytes: 3_000, transport: .lan, device: "aa11",
                    oldestQueuedAgeMs: 2_000)
            ])
        #expect(healthy.stalledPeers == 0)
        #expect(healthy.peerQueueAges.map(\.peer) == ["aa11", "fast"])
        #expect(!healthy.summary.contains("stalled"))
        #expect(healthy.summary.hasSuffix("outboxesParked=0"))

        // One device, a connection backlog past the deadline and a young lane frame: one peer,
        // at its oldest age.
        let stuck = HydrangeaQueueDiagnostics.make(
            outboxes: [
                HydrangeaLaneOutboxSnapshot(
                    lane: "root:AAAAAAAA", peer: "atlas", pendingFrames: 4, pendingBytes: 11_000,
                    oldestQueuedAgeMs: 5_000),
                HydrangeaLaneOutboxSnapshot(
                    lane: "root:AAAAAAAA", peer: "fast", pendingFrames: 0, pendingBytes: 0),
            ],
            connections: [
                ConnectionBacklogSnapshot(
                    peer: "atlas (lan)", backlogBytes: 22_000, bulkPaused: true, transport: .lan,
                    device: "atlas", oldestQueuedAgeMs: HydrangeaQueueDiagnostics.stalledAfterMs + 1)
            ])
        #expect(HydrangeaQueueDiagnostics.stalledAfterMs == 120_000)
        #expect(stuck.stalledPeers == 1)
        #expect(stuck.peerQueueAges == [
            .init(peer: "atlas", oldestQueuedAgeMs: 120_001, stalled: true)
        ])
        #expect(stuck.summary.hasSuffix("outboxesParked=0 stalledPeers=1 stalled=[atlas:120001ms]"))
    }
}

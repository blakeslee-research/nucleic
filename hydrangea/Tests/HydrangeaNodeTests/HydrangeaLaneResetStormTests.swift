import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// Canary 1027's lane reset storm: after a relaunch every lane a peer follows attaches without a
/// cursor, and ~25 listings and their chunk requests went out at once. A peer's first resets
/// (listing and the chunk fill after it) are capped (`maxConcurrentFirstResets`, 3): further cold
/// attaches wait, session and lease lanes ahead of root lanes, and start as earlier ones finish
/// or outlive their hold; a cursor-replayable attach, or a reset of a lane already attached, is
/// not counted. A waiting follower is sent nothing, and a session lane's native file goes out
/// whole once its reset starts. These drive served lanes on a virtual clock, with followers that
/// hold what they are handed until the test applies it (so a started reset stays in flight).
@Suite(.serialized) struct HydrangeaLaneResetStormTests {
    static let ownerID = "owner-mac"
    static let peerID = "follower-mac"

    /// Captured `environment.log` lines.
    final class LogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.withLock { stored.append(line) } }
        var lines: [String] { lock.withLock { stored } }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        func add() { lock.withLock { stored += 1 } }
        var value: Int { lock.withLock { stored } }
    }

    /// A served session lane (`Owner.make(session: true)`): its worktree, the native resume file
    /// its owner streams, and how often the owner read its transcript for a follower.
    struct Session {
        static let id = SessionID(rawValue: "storm-chat")
        static let subject = LaneSubject.session(sessionID: id)
        static let nativePath = "storm-native.jsonl"
        let worktree: String
        let native: URL
        let transcriptReads: Counter
    }

    struct Owner {
        let lanes: HydrangeaNodeLanes
        let clock: HydrangeaDrillVirtualClock
        let container: String
        /// The served root lanes, and each one's checkout.
        let subjects: [LaneSubject]
        let roots: [String]
        let session: Session?
        let log: LogBox

        static func make(
            lanes count: Int, cap: Int? = nil, ringOps: Int? = nil, session withSession: Bool = false
        ) async throws -> Owner {
            let container = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("lane-storm-\(UUID().uuidString)")
            var projects: [HydrangeaConvergenceProject] = []
            var subjects: [LaneSubject] = []
            var roots: [String] = []
            for index in 0..<count {
                let worktree = try await checkout(container, "root-\(index)", seed: index)
                let uuid = UUID()
                projects.append(HydrangeaConvergenceProject(
                    projectID: "p\(index)", name: "Project \(index)", projectUUID: uuid,
                    rootPath: worktree))
                subjects.append(.projectRoot(projectUUID: uuid, writerDeviceID: ownerID))
                roots.append(worktree)
            }
            let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
            let delegate = LaneTestDelegate()
            delegate.setProjects(projects)
            var session: Session?
            if withSession {
                let worktree = try await checkout(container, "session", seed: 99)
                delegate.setWorktree(
                    HydrangeaSessionWorktree(
                        sessionID: Session.id, path: worktree, branch: "main", projectUUID: UUID(),
                        ownerGeneration: 1, standbyDeviceID: peerID),
                    for: Session.id)
                let native = URL(fileURLWithPath: container).appendingPathComponent("native.jsonl")
                try HydrangeaLaneResetStormTests.blob(7, bytes: 192 * 1024).write(to: native)
                delegate.setNative(
                    HydrangeaNativeTranscriptLocation(
                        url: native, backendSessionID: "storm-native", relativePath: Session.nativePath),
                    for: Session.id)
                session = Session(worktree: worktree, native: native, transcriptReads: Counter())
            }
            let key = LaneTestMesh.key
            let log = LogBox()
            var environment = HydrangeaNodeLanesEnvironment(
                clock: clock.nodeClock, delegate: delegate,
                localDeviceID: { HydrangeaLaneResetStormTests.ownerID },
                standbyDeviceID: { nil },
                laneKey: { _, _ in key },
                root: URL(fileURLWithPath: (container as NSString).appendingPathComponent("state")),
                connectedPeerIDs: { [] },
                sendFollow: { _, _ in false },
                sendAck: { _, _ in false },
                installFrameHandler: { $0 ?? 1 },
                log: { log.add($0) })
            if let cap { environment.maxConcurrentFirstResets = cap }
            if let ringOps { environment.ringOps = ringOps }
            if let reads = session?.transcriptReads {
                // A transcript with nothing new, and an open trace tail the standby is sent.
                environment.transcriptEvents = { _, _ in
                    reads.add()
                    return (revertEpoch: nil, events: [])
                }
                environment.traceTail = { id in
                    HydrangeaTraceTail(
                        sessionID: id, generation: 1, events: [], liveThroughMs: 10_000, afterSeq: 0)
                }
            }
            return Owner(
                lanes: HydrangeaNodeLanes(environment: environment), clock: clock,
                container: container, subjects: subjects, roots: roots, session: session, log: log)
        }

        /// A git checkout under `container` with a README and 64 KiB of data.
        private static func checkout(_ container: String, _ name: String, seed: Int) async throws
            -> String
        {
            let worktree = (container as NSString).appendingPathComponent(name)
            try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
            try await GitRunner().checked(["init", "-q", "-b", "main"], in: worktree)
            try Data("# lane \(seed)\n".utf8).write(
                to: URL(fileURLWithPath: worktree).appendingPathComponent("README.md"))
            try HydrangeaLaneResetStormTests.blob(seed, bytes: 64 * 1024).write(
                to: URL(fileURLWithPath: worktree).appendingPathComponent("data.bin"))
            return worktree
        }

        func cleanup() { try? FileManager.default.removeItem(atPath: container) }
    }

    /// One lane's follower: holds the frames it is handed until `applyHeld`, then applies them to
    /// a real replica, acking (and re-attaching) as a node does. While its gate is closed its
    /// connection takes nothing: the frame in hand waits, and the owner's outbox fills behind it.
    actor Follower {
        let subject: LaneSubject
        let owner: HydrangeaNodeLanes
        let replica: LaneReplica
        private let sealer = LaneSealer(key: LaneTestMesh.key)
        private let peer: SyncLanePeer
        private let role: LaneFollowRole
        private let transcript: LaneTranscriptCursor?
        private var held: [LaneFrame] = []
        private var gate: [CheckedContinuation<Void, Never>]?
        private(set) var framesReceived = 0
        private(set) var resetsReceived = 0
        private(set) var attaches = 0
        var sawReset: Bool { resetsReceived > 0 }

        init(
            subject: LaneSubject, owner: Owner, peerID: String = HydrangeaLaneResetStormTests.peerID,
            role: LaneFollowRole = .follower, transcript: LaneTranscriptCursor? = nil
        ) {
            self.subject = subject
            self.owner = owner.lanes
            self.role = role
            self.transcript = transcript
            peer = SyncLanePeer(deviceID: peerID, grantedScope: .control)
            let root = URL(fileURLWithPath: owner.container)
                .appendingPathComponent("follower-\(UUID().uuidString)")
            replica = LaneReplica(
                subject: subject, treeRoot: root.appendingPathComponent("tree"),
                stateRoot: root.appendingPathComponent("state"),
                cache: LaneChunkCache(directory: root.appendingPathComponent("chunks")))
        }

        func accept(_ frame: LaneFrame) async -> Bool {
            if gate != nil {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    gate?.append(continuation)
                }
            }
            held.append(frame)
            framesReceived += 1
            if frame.reset != nil { resetsReceived += 1 }
            return true
        }

        func closeGate() { if gate == nil { gate = [] } }

        func openGate() {
            let waiting = gate ?? []
            gate = nil
            for waiter in waiting { waiter.resume() }
        }

        func attach() async {
            attaches += 1
            await owner.serve(
                LaneFollowRequest(
                    subject: subject, role: role, cursor: replica.cursor, transcript: transcript),
                from: peer, sink: { [weak self] frame in await self?.accept(frame) ?? false })
        }

        func applyHeld() async {
            let frames = held
            held = []
            for frame in frames where frame.end == nil {
                let receipt = replica.receive(frame, sealer: sealer)
                if let ack = receipt.ack { await owner.receiveAck(ack, from: peer) }
                if receipt.reattach {
                    if receipt.resetRequired { replica.dropCursor() }
                    await attach()
                }
            }
        }

        func converged(with treeID: String?) -> Bool { treeID != nil && replica.treeID == treeID }

        /// The lane's copy of a native resume file.
        func native(_ relativePath: String) -> Data? {
            replica.nativeFile(relativePath).flatMap { FileManager.default.contents(atPath: $0.path) }
        }
    }

    static func blob(_ seed: Int, bytes: Int) -> Data {
        var state = UInt64(truncatingIfNeeded: seed &+ 1) &* 0x9E37_79B9_7F4A_7C15 | 1
        var words = [UInt64](repeating: 0, count: bytes / 8)
        for index in words.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[index] = state
        }
        return words.withUnsafeBytes { Data($0) }
    }

    /// Lets the drains, acks and slot hand-offs in flight run.
    static func settle() async {
        for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Lanes whose reset frames reached their follower and that are not converged: the first
    /// resets in flight as the followers see them, independent of the owner's own bookkeeping.
    static func inFlight(_ owner: Owner, _ followers: [Follower]) async -> Int {
        var count = 0
        for follower in followers {
            let tree = await owner.lanes.servedTreeID(follower.subject)
            if await follower.sawReset, !(await follower.converged(with: tree)) { count += 1 }
        }
        return count
    }

    /// Applies what the followers hold, round after round, until every one converged; returns
    /// whether they did and the most first resets seen in flight at once.
    static func runToConvergence(
        _ owner: Owner, _ followers: [Follower], rounds: Int = 300
    ) async -> (converged: Bool, peak: Int) {
        var peak = 0
        for _ in 0..<rounds {
            for follower in followers { await follower.applyHeld() }
            await settle()
            peak = max(peak, await inFlight(owner, followers))
            var all = true
            for follower in followers {
                let tree = await owner.lanes.servedTreeID(follower.subject)
                if !(await follower.converged(with: tree)) { all = false }
            }
            if all { return (true, peak) }
            owner.clock.advance(by: .seconds(1))
            await owner.lanes.tick()
        }
        return (false, peak)
    }

    private func attachAll(_ followers: [Follower]) async {
        for follower in followers {
            await follower.attach()
            await Self.settle()
        }
    }

    private func started(_ followers: [Follower]) async -> [Int] {
        var out: [Int] = []
        for (index, follower) in followers.enumerated() where await follower.framesReceived > 0 {
            out.append(index)
        }
        return out
    }

    @Test func tenColdLanesStartAtMostThreeFirstResetsAndAllComplete() async throws {
        let owner = try await Owner.make(lanes: 10)
        defer { owner.cleanup() }
        let followers = owner.subjects.map { Follower(subject: $0, owner: owner) }

        await attachAll(followers)
        // Three lanes got their listing; the other seven wait, in attach order.
        #expect(await started(followers) == [0, 1, 2])
        let state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.active == Set(owner.subjects[0..<3]))
        #expect(state.waiting == Array(owner.subjects[3...]))
        #expect(await owner.lanes.stats.firstResetsDeferred == 7)

        let outcome = await Self.runToConvergence(owner, followers)
        #expect(outcome.converged)
        #expect(outcome.peak <= 3)
        #expect(outcome.peak >= 1)
        let end = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(end.active.isEmpty)
        #expect(end.waiting.isEmpty)
        #expect(await owner.lanes.stats.firstResetsPromoted == 7)
    }

    @Test func aWaitingLaneKeepsItsPlaceWhenItAttachesAgain() async throws {
        let owner = try await Owner.make(lanes: 5)
        defer { owner.cleanup() }
        let followers = owner.subjects.map { Follower(subject: $0, owner: owner) }
        await attachAll(followers)
        #expect(await started(followers) == [0, 1, 2])

        // The follower of lane 3 stalled and attached again: still first in the line.
        await followers[3].attach()
        await Self.settle()
        let state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.waiting == Array(owner.subjects[3...]))
        #expect(await owner.lanes.stats.firstResetsDeferred == 2)

        let outcome = await Self.runToConvergence(owner, followers)
        #expect(outcome.converged)
        #expect(outcome.peak <= 3)
    }

    @Test func aCursorReplayableAttachIsNotCounted() async throws {
        let owner = try await Owner.make(lanes: 5)
        defer { owner.cleanup() }
        let followers = owner.subjects.map { Follower(subject: $0, owner: owner) }
        // Lane 0 converges on its own first.
        await followers[0].attach()
        await Self.settle()
        let first = await Self.runToConvergence(owner, [followers[0]])
        #expect(first.converged)

        // Lanes 1-3 fill the cap's three slots and lane 4 waits.
        for follower in followers[1...4] {
            await follower.attach()
            await Self.settle()
        }
        #expect(await started(followers).filter { $0 != 0 } == [1, 2, 3])
        let before = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(before.active.count == 3)
        #expect(before.waiting == [owner.subjects[4]])

        // Lane 0 attaches again with its cursor: served at once, in no slot and not in the line.
        let received = await followers[0].framesReceived
        await followers[0].attach()
        await Self.settle()
        #expect(await followers[0].framesReceived > received)
        let after = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(after.active == before.active)
        #expect(after.waiting == before.waiting)
        #expect(!after.active.contains(owner.subjects[0]))
        #expect(await followers[4].framesReceived == 0)

        let outcome = await Self.runToConvergence(owner, followers)
        #expect(outcome.converged)
    }

    @Test func eachPeerHasItsOwnSlots() async throws {
        let owner = try await Owner.make(lanes: 4, cap: 2)
        defer { owner.cleanup() }
        let one = owner.subjects.map { Follower(subject: $0, owner: owner, peerID: "mac-one") }
        let two = owner.subjects.map { Follower(subject: $0, owner: owner, peerID: "mac-two") }
        await attachAll(one)
        await attachAll(two)
        #expect(await started(one) == [0, 1])
        #expect(await started(two) == [0, 1])
        // The same lanes wait for each peer, and each wait counts.
        #expect(await owner.lanes.stats.firstResetsDeferred == 4)
        let outcome = await Self.runToConvergence(owner, one + two)
        #expect(outcome.converged)
        #expect(await owner.lanes.stats.firstResetsPromoted == 4)
    }

    @Test func theCapIsConfigurable() async throws {
        // One slot: lanes go one at a time.
        let single = try await Owner.make(lanes: 4, cap: 1)
        defer { single.cleanup() }
        let ones = single.subjects.map { Follower(subject: $0, owner: single) }
        await attachAll(ones)
        #expect(await started(ones) == [0])
        let serial = await Self.runToConvergence(single, ones)
        #expect(serial.converged)
        #expect(serial.peak == 1)

        // Five slots: six lanes, five start.
        let wide = try await Owner.make(lanes: 6, cap: 5)
        defer { wide.cleanup() }
        let fives = wide.subjects.map { Follower(subject: $0, owner: wide) }
        await attachAll(fives)
        #expect(await started(fives) == [0, 1, 2, 3, 4])
        let parallel = await Self.runToConvergence(wide, fives)
        #expect(parallel.converged)
        #expect(parallel.peak <= 5)

        // The default is three.
        #expect(HydrangeaNodeLanesEnvironment(
            clock: single.clock.nodeClock, delegate: LaneTestDelegate(),
            localDeviceID: { nil }, standbyDeviceID: { nil }, laneKey: { _, _ in nil },
            root: URL(fileURLWithPath: "/tmp"), connectedPeerIDs: { [] },
            sendFollow: { _, _ in false }, sendAck: { _, _ in false },
            installFrameHandler: { $0 }, log: { _ in }).maxConcurrentFirstResets == 3)
    }

    @Test func aDroppedFollowerFreesItsSlot() async throws {
        let owner = try await Owner.make(lanes: 4)
        defer { owner.cleanup() }
        let followers = owner.subjects.map { Follower(subject: $0, owner: owner) }
        await attachAll(followers)
        #expect(await started(followers) == [0, 1, 2])

        // The peer's connection goes: its slots and its place in the line go with it.
        await owner.lanes.peerGone(Self.peerID)
        await Self.settle()
        let state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.active.isEmpty)
        #expect(state.waiting.isEmpty)
    }

    @Test func theHoldLimitRunsFromTheGrantAndAReattachDoesNotRenewIt() async throws {
        let owner = try await Owner.make(lanes: 4)
        defer { owner.cleanup() }
        let followers = owner.subjects.map { Follower(subject: $0, owner: owner) }
        await attachAll(followers)
        #expect(await started(followers) == [0, 1, 2])

        // The followers never finish. A minute in, every slot is still held; lane 0 attaches
        // again (cold) and keeps its slot, from when it was granted.
        owner.clock.advance(by: .seconds(60))
        await owner.lanes.tick()
        await Self.settle()
        var state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.active == Set(owner.subjects[0..<3]))
        #expect(state.waiting == [owner.subjects[3]])
        await followers[0].attach()
        await Self.settle()
        state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.active == Set(owner.subjects[0..<3]))

        // Past the limit from the grant every slot goes, lane 0's too, and lane 3 starts.
        owner.clock.advance(by: .seconds(61))
        await owner.lanes.tick()
        await Self.settle()
        state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.active == Set([owner.subjects[3]]))
        #expect(state.waiting.isEmpty)
        #expect(await followers[3].framesReceived > 0)
        #expect(await owner.lanes.stats.firstResetsPromoted == 1)
    }

    @Test func aBudgetResetOfAnAttachedLaneTakesNoSlot() async throws {
        let owner = try await Owner.make(lanes: 4, ringOps: 2)
        defer { owner.cleanup() }
        let followers = owner.subjects.map { Follower(subject: $0, owner: owner) }
        // Lane 0 finishes its first reset alone; then lanes 1-3 hold every slot.
        await followers[0].attach()
        await Self.settle()
        #expect(await Self.runToConvergence(owner, [followers[0]]).converged)
        await attachAll(Array(followers[1...]))
        let full = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(full.active == Set(owner.subjects[1...]))
        #expect(full.waiting.isEmpty)

        // Lane 0's connection stops taking frames while its root keeps changing: its outbox
        // fills, the follower parks, and the ring (two ops) moves past what it was sent. The
        // capture that finds it behind begins its reset, which has not started: nothing is
        // logged yet.
        let resets = await owner.lanes.servedStats(owner.subjects[0])?.resets ?? 0
        await followers[0].closeGate()
        let readme = URL(fileURLWithPath: owner.roots[0]).appendingPathComponent("README.md")
        for round in 0..<8 {
            try Data("round \(round) \(String(repeating: "x", count: round))\n".utf8).write(to: readme)
            owner.clock.advance(by: .seconds(3))
            await owner.lanes.tick()
            await Self.settle()
        }
        #expect(!owner.log.lines.contains { $0.contains("reason=budget") })

        // The connection drains: the reset's first part goes out at once, though every slot is
        // held. It takes none and waits for none.
        await followers[0].openGate()
        var waits = 0
        while await followers[0].resetsReceived < 2, waits < 100 {
            waits += 1
            try await Task.sleep(for: .milliseconds(5))
        }
        await Self.settle()
        let stats = try #require(await owner.lanes.servedStats(owner.subjects[0]))
        #expect(stats.budgetResets == 1)
        #expect(stats.resets == resets + 1)
        #expect(await followers[0].resetsReceived == 2)
        let after = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(after.active == Set(owner.subjects[1...]))
        #expect(after.waiting.isEmpty)
        #expect(await owner.lanes.stats.firstResetsDeferred == 0)
        #expect(await Self.runToConvergence(owner, [followers[0]]).converged)
        #expect(owner.log.lines.contains { $0.contains("reason=budget") })
    }

    @Test func aWaitingSessionLaneIsSentNothingAndGetsItsWholeNativeFileOnceItStarts()
        async throws
    {
        let owner = try await Owner.make(lanes: 4, session: true)
        defer { owner.cleanup() }
        let session = try #require(owner.session)
        let roots = owner.subjects.map { Follower(subject: $0, owner: owner) }
        let standby = Follower(
            subject: Session.subject, owner: owner, role: .standby,
            transcript: LaneTranscriptCursor(afterSeq: 0))
        // Three root lanes take the slots and a fourth waits; the session lane, attached last,
        // waits ahead of it.
        await attachAll(roots)
        await standby.attach()
        await Self.settle()
        var state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.active == Set(owner.subjects[0..<3]))
        #expect(state.waiting == [Session.subject, owner.subjects[3]])

        // While it waits the backend writes on, and the owner pumps the session every tick: the
        // standby is sent nothing (no trace tail, keepalive or transcript), so it never attaches
        // again, and nothing is read for it.
        var expected = try Data(contentsOf: session.native)
        for round in 0..<6 {
            let more = Self.blob(100 + round, bytes: 8 * 1024)
            let handle = try FileHandle(forWritingTo: session.native)
            try handle.seekToEnd()
            try handle.write(contentsOf: more)
            try handle.close()
            expected.append(more)
            owner.clock.advance(by: .seconds(1))
            await owner.lanes.tick()
            await Self.settle()
            await standby.applyHeld()
        }
        #expect(await standby.framesReceived == 0)
        #expect(await standby.attaches == 1)
        #expect(await owner.lanes.servedStats(Session.subject)?.resets == 1)
        #expect(await owner.lanes.stats.nativePollsDeferred > 0)
        #expect(session.transcriptReads.value == 0)
        #expect(!owner.log.lines.contains { $0.hasPrefix("lanes: reset \(Owner.describe(Session.subject))") })

        // Root 0 finishes: its slot goes to the session lane, ahead of root 3.
        #expect(await Self.runToConvergence(owner, [roots[0]]).converged)
        state = await owner.lanes.firstResetState(peer: Self.peerID)
        #expect(state.active == Set([owner.subjects[1], owner.subjects[2], Session.subject]))
        #expect(state.waiting == [owner.subjects[3]])
        #expect(await standby.framesReceived > 0)

        // Everything converges; the standby's native copy is the whole file, the bytes written
        // while it waited included, and its first attach was its only one.
        #expect(await Self.runToConvergence(owner, roots + [standby]).converged)
        var rounds = 0
        while await standby.native(Session.nativePath) != expected, rounds < 100 {
            rounds += 1
            owner.clock.advance(by: .seconds(1))
            await owner.lanes.tick()
            await Self.settle()
            await standby.applyHeld()
        }
        #expect(await standby.native(Session.nativePath) == expected)
        #expect(await standby.attaches == 1)
        let served = try #require(await owner.lanes.servedStats(Session.subject))
        #expect(served.resets == 1)
        #expect(served.traceTailFrames > 0)
        let resetLines = owner.log.lines.filter {
            $0.hasPrefix("lanes: reset \(Owner.describe(Session.subject)) for \(Self.peerID): ")
        }
        #expect(resetLines.count == 1)
        #expect(resetLines.first?.contains("reason=first-attach") == true)
    }

    @Test func aFollowerAttachesItsSessionLanesBeforeItsRootLanes() async throws {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lane-storm-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: container) }
        let local = "standby-mac"
        var projects: [HydrangeaConvergenceProject] = []
        for index in 0..<3 {
            let checkout = (container as NSString).appendingPathComponent("checkout-\(index)")
            try FileManager.default.createDirectory(atPath: checkout, withIntermediateDirectories: true)
            try await GitRunner().checked(["init", "-q", "-b", "main"], in: checkout)
            projects.append(HydrangeaConvergenceProject(
                projectID: "p\(index)", name: "Project \(index)", projectUUID: UUID(),
                rootPath: checkout, rootSourceDeviceID: Self.ownerID))
        }
        let delegate = LaneTestDelegate()
        delegate.setProjects(projects)
        delegate.setFollowsRootLanes(true)
        delegate.setCandidates([HydrangeaStandbyCandidate(
            sessionID: Session.id, ownerDeviceID: Self.ownerID, ownerGeneration: 1, complete: true,
            projectUUID: projects[0].projectUUID, standbyDeviceID: local)])
        let follows = LogBox()
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let key = LaneTestMesh.key
        let lanes = HydrangeaNodeLanes(environment: HydrangeaNodeLanesEnvironment(
            clock: clock.nodeClock, delegate: delegate,
            localDeviceID: { local }, standbyDeviceID: { nil }, laneKey: { _, _ in key },
            root: URL(fileURLWithPath: (container as NSString).appendingPathComponent("state")),
            connectedPeerIDs: { [HydrangeaLaneResetStormTests.ownerID] },
            sendFollow: { request, _ in
                follows.add(HydrangeaNodeLanes.describe(request.subject))
                return true
            },
            sendAck: { _, _ in false }, installFrameHandler: { $0 ?? 1 }, log: { _ in }))
        await lanes.tick()
        // The owner gives this peer's cold attaches their first-reset slots in the order they
        // come: the standby's session lane asks first, then the roots.
        let order = follows.lines
        #expect(order.count == 4)
        #expect(order.first == HydrangeaNodeLanes.describe(Session.subject))
        #expect(order.dropFirst().allSatisfy { $0.hasPrefix("root ") })
        await lanes.stop()
    }

    @Test func resetStartsAreLoggedAtACappedRate() async throws {
        let owner = try await Owner.make(lanes: 4)
        defer { owner.cleanup() }
        let followers = owner.subjects.map { Follower(subject: $0, owner: owner) }
        await attachAll(followers)
        // Three resets started; lane 3 waits for a slot, and a reset that has not started is
        // not one. The same lane attaching again within 10 s adds no line.
        await followers[0].attach()
        await Self.settle()
        let resetLines = owner.log.lines.filter { $0.hasPrefix("lanes: reset ") }
        #expect(resetLines.count == 3)
        #expect(!resetLines.contains { $0.contains(Owner.describe(owner.subjects[3])) })
        let line = try #require(resetLines.first {
            $0.contains(Owner.describe(owner.subjects[0]))
        })
        #expect(line.hasPrefix(
            "lanes: reset \(Owner.describe(owner.subjects[0])) for \(Self.peerID): reason=first-attach parts="))
        #expect(line.contains(" bytes="))

        // After the interval the lane may log again; the minute's summary comes once.
        owner.clock.advance(by: .seconds(11))
        await followers[0].attach()
        await Self.settle()
        #expect(owner.log.lines.filter { $0.hasPrefix("lanes: reset ") }.count == 4)
        owner.clock.advance(by: .seconds(61))
        await owner.lanes.tick()
        await Self.settle()
        let summaries = owner.log.lines.filter { $0.hasPrefix("lanes: resets for \(Self.peerID)") }
        #expect(summaries.count == 1)
        // Three lanes, lane 0 again at once (no line, still counted) and again after 11 s; lane
        // 3 deferred and not yet given a slot.
        #expect(summaries.first?.contains("resets=5 lanes=3") == true)
        #expect(summaries.first?.contains("first-attach=5") == true)
        #expect(summaries.first?.hasSuffix(" deferred=1 promoted=0 missingBytes=0") == true)
    }

    @Test func missingChunksAreLoggedPerAckAtACappedRate() async throws {
        let owner = try await Owner.make(lanes: 1)
        defer { owner.cleanup() }
        let follower = Follower(subject: owner.subjects[0], owner: owner)
        await follower.attach()
        await Self.settle()
        _ = await Self.runToConvergence(owner, [follower])
        let lines = owner.log.lines.filter { $0.contains(" missing chunks=") }
        #expect(lines.count == 1)
        let line = try #require(lines.first)
        #expect(line.hasPrefix(
            "lanes: \(Owner.describe(owner.subjects[0])) for \(Self.peerID) missing chunks="))
        #expect(line.contains(" bytes="))
    }
}

extension HydrangeaLaneResetStormTests.Owner {
    static func describe(_ subject: LaneSubject) -> String { HydrangeaNodeLanes.describe(subject) }
}

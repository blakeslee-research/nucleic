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

}

extension HydrangeaLaneResetStormTests.Owner {
    static func describe(_ subject: LaneSubject) -> String { HydrangeaNodeLanes.describe(subject) }
}

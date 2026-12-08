import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol
@testable import HydrangeaNode

/// What phase 1's follow costs on virtual time: a pin's objects are applied once per identity,
/// a follow that leaves refs pending (a dirty root behind a live root lane, a deferred root)
/// retries only its refs, and a follow that throws backs off instead of re-applying every pass.
/// Atlas, Canary 1040: the same pin was re-applied every 2 s for hours (about 80 `index-pack`
/// spawns a minute, the writer lease held 16 to 25 s a pass).
@Suite(.serialized) struct HydrangeaNodeConvergenceFollowCostTests {
    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private static let writer = "d16b532c-0000-4000-8000-000000000001"
    private static let canary = "refs/heads/canary"
    private static let objects = HydrangeaPinnedCheckoutObjects(
        branchTipSHA: String(repeating: "a", count: 40),
        worktreeTreeSHA: String(repeating: "b", count: 40), indexTreeSHA: nil)

    private struct Failure: Error, CustomStringConvertible {
        var description: String { "scripted failure" }
    }

    /// Everything the fakes read and record, behind one lock.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var _pins: [HydrangeaMaterializationPin] = []
        private var _laneLive = false
        private var _applyFails = false
        private var _applyTimes: [Date] = []
        private var _followThrows = false
        private var _refs: [String: ProjectConvergenceFollower.RefOutcome] = [:]
        private var _rootWhenFollowed: ProjectConvergenceFollower.RootOutcome = .alreadyConverged
        private var _follows: [(at: Date, followRoot: Bool, objects: HydrangeaPinnedCheckoutObjects)] = []
        private var _lines: [String] = []

        var pins: [HydrangeaMaterializationPin] {
            get { lock.withLock { _pins } }
            set { lock.withLock { _pins = newValue } }
        }
        var laneLive: Bool {
            get { lock.withLock { _laneLive } }
            set { lock.withLock { _laneLive = newValue } }
        }
        var applyFails: Bool {
            get { lock.withLock { _applyFails } }
            set { lock.withLock { _applyFails = newValue } }
        }
        var followThrows: Bool {
            get { lock.withLock { _followThrows } }
            set { lock.withLock { _followThrows = newValue } }
        }
        var refs: [String: ProjectConvergenceFollower.RefOutcome] {
            get { lock.withLock { _refs } }
            set { lock.withLock { _refs = newValue } }
        }
        var rootWhenFollowed: ProjectConvergenceFollower.RootOutcome {
            get { lock.withLock { _rootWhenFollowed } }
            set { lock.withLock { _rootWhenFollowed = newValue } }
        }
        var applyTimes: [Date] { lock.withLock { _applyTimes } }
        var applies: Int { applyTimes.count }
        var follows: [(at: Date, followRoot: Bool, objects: HydrangeaPinnedCheckoutObjects)] {
            lock.withLock { _follows }
        }
        var lines: [String] { lock.withLock { _lines } }
        var applyLines: [String] {
            lines.filter { $0.hasPrefix("convergence: apply project=") }
        }
        var skipLines: [String] {
            lines.filter { $0.hasPrefix("convergence: apply skipped ") }
        }

        func apply(at now: Date) -> Result<HydrangeaPinnedCheckoutObjects, any Error>? {
            lock.withLock {
                _applyTimes.append(now)
                return _applyFails ? .failure(Failure()) : .success(HydrangeaNodeConvergenceFollowCostTests.objects)
            }
        }

        func follow(
            at now: Date, followRoot: Bool, objects: HydrangeaPinnedCheckoutObjects
        ) throws -> (
            refs: [String: ProjectConvergenceFollower.RefOutcome],
            root: ProjectConvergenceFollower.RootOutcome
        ) {
            try lock.withLock {
                _follows.append((now, followRoot, objects))
                if _followThrows { throw Failure() }
                return (_refs, followRoot ? _rootWhenFollowed : .notFollowed)
            }
        }

        func log(_ line: String) { lock.withLock { _lines.append(line) } }
    }

    private struct Fixture {
        let clock: HydrangeaDrillVirtualClock
        let convergence: HydrangeaNodeConvergence
        let script: Script
        let project: HydrangeaConvergenceProject
        let source: UUID
        let fence: HydrangeaProjectMutationFence

        /// One pass of the 2 s loop.
        func pass() async { await convergence.followPass() }

        func advance(seconds: Int64) { clock.advance(by: .seconds(seconds)) }

        /// Seconds since the epoch of each scripted apply and follow.
        var applySeconds: [Int] { script.applyTimes.map { Int($0.timeIntervalSince(epoch)) } }
        var followSeconds: [Int] { script.follows.map { Int($0.at.timeIntervalSince(epoch)) } }

        func setPin(history: String, root: String) {
            script.pins = [HydrangeaMaterializationPin(
                sourceDeviceID: writer, projectUUID: source,
                history: HydrangeaPinnedHead(
                    projectUUID: source, stream: .history, writerDeviceID: writer,
                    manifestID: history, ownerGeneration: 1, snapshotSeq: 1),
                rootCheckout: HydrangeaPinnedHead(
                    projectUUID: source, stream: .worktreeSnapshot, writerDeviceID: writer,
                    manifestID: root, ownerGeneration: 1, snapshotSeq: 1),
                branches: [HydrangeaPinnedBranch(
                    ref: canary, tipSHA: String(repeating: "a", count: 40))],
                headBranch: "canary", headTipSHA: String(repeating: "a", count: 40))]
        }

        private var epoch: Date { HydrangeaNodeConvergenceFollowCostTests.epoch }
        private var writer: String { HydrangeaNodeConvergenceFollowCostTests.writer }
        private var canary: String { HydrangeaNodeConvergenceFollowCostTests.canary }
    }

    private func fixture() async -> Fixture {
        let clock = HydrangeaDrillVirtualClock(start: Self.epoch)
        let own = UUID()
        let source = UUID()
        let project = HydrangeaConvergenceProject(
            projectID: "nucleic", name: "nucleic", projectUUID: own,
            rootPath: "/nonexistent-follow-cost", sourceNamespaces: [source],
            rootSourceDeviceID: Self.writer)
        let script = Script()
        let fence = HydrangeaProjectMutationFence()
        var environment = HydrangeaNodeConvergenceEnvironment(
            clock: clock.nodeClock,
            delegate: ScriptedConvergenceDelegate(candidates: [], projects: [project]),
            fence: fence,
            followablePins: { namespace in .success(namespace == source ? script.pins : []) },
            applyFollowedPinObjects: { _, _ in script.apply(at: clock.now()) },
            captureTargets: { [] }, capture: { _ in false }, localDeviceID: { "host" },
            standbyDeviceID: { nil }, connectedPeerIDs: { [] }, coverageChanged: {},
            log: { script.log($0) })
        environment.rootLaneLive = { _, _ in script.laneLive }
        let convergence = HydrangeaNodeConvergence(environment: environment)
        await convergence.overrideFollower { _, objects, _, followRoot in
            try script.follow(at: clock.now(), followRoot: followRoot, objects: objects)
        }
        let f = Fixture(
            clock: clock, convergence: convergence, script: script, project: project,
            source: source, fence: fence)
        f.setPin(history: "history-1-manifest", root: "rootchk-1-manifest")
        return f
    }

    /// Atlas's case: the canary fast-forward refused on a dirty root, and this node runs the
    /// writer's root lane, so no root replay carries the branch.
    private func dirtyRootBehindLiveLane(_ f: Fixture) {
        f.script.laneLive = true
        f.script.refs = [Self.canary: .deferredDirtyRoot]
        f.script.rootWhenFollowed = .replayed(backupRef: nil)
    }

    @Test func deferredDirtyRootWithLiveLaneAppliesObjectsOnce() async {
        let f = await fixture()
        dirtyRootBehindLiveLane(f)
        for _ in 0..<20 {
            await f.pass()
            f.advance(seconds: 2)
        }
        #expect(f.script.applies == 1)
        // Passes at 0, 2, ... 38 s: the refs alone are tried again once 30 s have passed.
        #expect(f.followSeconds == [0, 30])
        #expect(f.script.follows.allSatisfy { !$0.followRoot && $0.objects == Self.objects })
        #expect(f.script.applyLines.count == 1)
        #expect(f.script.applyLines.first.map {
            $0.contains("project=nucleic writer=d16b532c history=history- root=rootchk-")
                && $0.contains("laneLive=true outcome=refsPending ms=0")
        } == true)
        #expect(f.script.lines.contains {
            $0.contains("refs/heads/canary deferredDirtyRoot laneLive=true")
        })
        // One skip line in the 60 s window, from the first skipped pass.
        #expect(f.script.skipLines == [
            "convergence: apply skipped project=nucleic writer=d16b532c reason=refsPending"
                + " skipped=1 nextRetryIn=28s retries=0",
        ])
    }

}

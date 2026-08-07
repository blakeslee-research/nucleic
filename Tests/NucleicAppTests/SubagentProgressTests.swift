import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

/// The counts behind the Subagents panel's header line and the composer's working card. Both
/// surfaces read the same struct, so these pin the arithmetic once for both.
@Suite("Subagent progress")
struct SubagentProgressTests {

    /// A worker session as the list projection sees it: only status/disposition/timing matter to
    /// the tally.
    private func worker(
        _ name: String,
        status: SessionStatus,
        disposition: TurnDisposition? = nil,
        pendingApprovals: Int = 0,
        sequence: OrchestraSequencePlacement? = nil,
        batch: OrchestraBatchPlacement? = nil,
        createdAt: TimeInterval
    ) -> SessionSummary {
        let session = Session(
            id: SessionID(rawValue: name),
            projectID: ProjectID(rawValue: "p"),
            backend: .claudeCode,
            title: name,
            status: status,
            spawnedBySessionID: SessionID(rawValue: "parent"),
            rootSpawnedBySessionID: SessionID(rawValue: "parent"),
            orchestraSequence: sequence,
            orchestraBatch: batch,
            transcriptPath: "/tmp/\(name).jsonl",
            lastTurnDisposition: disposition,
            createdAt: Date(timeIntervalSince1970: createdAt),
            updatedAt: Date(timeIntervalSince1970: createdAt))
        return SessionSummary(session, pendingApprovalCount: pendingApprovals)
    }

    /// The panel groups a durable sequence even when creation-time order is interleaved with other
    /// workers, and uses explicit step numbers rather than adjacency to reconstruct its chain.
    @Test func panelGroupingBuildsConnectedSequencesInStepOrder() {
        let sequenceID = "sequence-a"
        let step2 = worker(
            "build", status: .running,
            sequence: OrchestraSequencePlacement(
                id: sequenceID, name: "pipeline", purpose: "ordered work",
                step: 2, count: 3, dependsOnWorkerID: SessionID(rawValue: "inspect")),
            createdAt: 2)
        let plain = worker("standalone", status: .running, createdAt: 1)
        let step1 = worker(
            "inspect", status: .finished,
            sequence: OrchestraSequencePlacement(
                id: sequenceID, name: "pipeline", purpose: "ordered work",
                step: 1, count: 3),
            createdAt: 3)
        let step3 = worker(
            "review", status: .running,
            sequence: OrchestraSequencePlacement(
                id: sequenceID, name: "pipeline", purpose: "ordered work",
                step: 3, count: 3, dependsOnWorkerID: SessionID(rawValue: "build")),
            createdAt: 4)

        let groups = SubagentPanelGroup.arrange([plain, step2, step1, step3])
        #expect(groups.count == 2)
        guard case .worker(let standalone) = groups[0],
            case .sequence(_, let name, let purpose, let steps) = groups[1]
        else {
            Issue.record("expected one standalone row followed by one sequence group")
            return
        }
        #expect(standalone.id == plain.id)
        #expect(name == "pipeline")
        #expect(purpose == "ordered work")
        #expect(steps.map(\.id) == [step1.id, step2.id, step3.id])
    }

    /// Independent plan batches remain intact even when their workers are interleaved with a
    /// later batch or a standalone spawn in creation-time order.
    @Test func panelGroupingKeepsPlanBatchesTogether() {
        let explore = OrchestraBatchPlacement(
            id: "batch-explore", name: "explore", purpose: "map the existing code")
        let implement = OrchestraBatchPlacement(
            id: "batch-implement", name: "implement", purpose: "make the change")
        let exploreOne = worker("explore-one", status: .running, batch: explore, createdAt: 1)
        let standalone = worker("standalone", status: .running, createdAt: 2)
        let implementOne = worker("implement-one", status: .running, batch: implement, createdAt: 3)
        let exploreTwo = worker("explore-two", status: .finished, batch: explore, createdAt: 4)

        let groups = SubagentPanelGroup.arrange(
            [exploreOne, standalone, implementOne, exploreTwo])
        #expect(groups.count == 3)
        guard case .batch(_, let exploreName, let explorePurpose, let exploreWorkers) = groups[0],
            case .worker(let plain) = groups[1],
            case .batch(_, let implementName, _, let implementWorkers) = groups[2]
        else {
            Issue.record("expected the two durable plan batches around the standalone worker")
            return
        }
        #expect(exploreName == "explore")
        #expect(explorePurpose == "map the existing code")
        #expect(exploreWorkers.map(\.id) == [exploreOne.id, exploreTwo.id])
        #expect(plain.id == standalone.id)
        #expect(implementName == "implement")
        #expect(implementWorkers.map(\.id) == [implementOne.id])
    }

    /// A worker reaches Done the moment its autonomous turn finishes, while archival is a separate
    /// supervisor decision. So "done" comes from the run's outcome: `.finished`, or any
    /// `.awaitingInput` stop. Everything else is working, and an errored or interrupted run failed.
    @Test func stateReadsTheRunOutcome() {
        #expect(SubagentRunState(summary: worker("a", status: .finished, createdAt: 0)) == .done)
        #expect(
            SubagentRunState(
                summary: worker("b", status: .awaitingInput, disposition: .completed, createdAt: 0))
                == .done)
        // An unclassified stop is still Done: subagents do not become interactive chats.
        #expect(
            SubagentRunState(summary: worker("c", status: .awaitingInput, createdAt: 0)) == .done)
        #expect(SubagentRunState(summary: worker("d", status: .running, createdAt: 0)) == .running)
        #expect(SubagentRunState(summary: worker("e", status: .error, createdAt: 0)) == .failed)
        #expect(SubagentRunState(summary: worker("f", status: .interrupted, createdAt: 0)) == .failed)
    }

    /// The tally counts each bucket and reports blocked workers as a subset of the running ones —
    /// a worker waiting on an approval hasn't finished, it just won't move on its own.
    @Test func tallyCountsEachBucket() {
        let progress = SubagentProgress([
            worker("run", status: .running, createdAt: 0),
            worker("blocked", status: .awaitingApproval, pendingApprovals: 1, createdAt: 0),
            worker("done", status: .finished, createdAt: 0),
            worker("failed", status: .error, createdAt: 0),
        ])
        #expect(progress.running == 2)
        #expect(progress.blocked == 1)
        #expect(progress.done == 1)
        #expect(progress.failed == 1)
        #expect(progress.total == 4)
        #expect(progress.isActive)
        #expect(progress.fraction == 0.5)
        #expect(progress.summary == "2 working · 1 done · 1 failed")
    }

    /// The composer fallback folds the worker's persisted lock transitions: waiting is represented,
    /// then acquired/released retire those paths without hiding another path that remains queued.
    @Test func lockWaitPresentationFollowsLatestLifecycleEvent() throws {
        let summary = worker("lock worker", status: .running, createdAt: 0)
        let waiting = try #require(SubagentLockWaitPresentation(
            summary: summary,
            lockEvents: [NoteLock(state: .waiting, paths: ["Sources/App.swift"])]))
        #expect(waiting.id == summary.id)
        #expect(waiting.title == "lock worker")
        #expect(waiting.paths == ["Sources/App.swift"])

        #expect(SubagentLockWaitPresentation(
            summary: summary,
            lockEvents: [
                NoteLock(state: .waiting, paths: ["Sources/App.swift"]),
                NoteLock(state: .acquired, paths: ["Sources/App.swift"]),
            ]) == nil)
        let overlapping = try #require(SubagentLockWaitPresentation(
            summary: summary,
            lockEvents: [
                NoteLock(state: .waiting, paths: ["Sources/A.swift"]),
                NoteLock(state: .waiting, paths: ["Sources/B.swift"]),
                NoteLock(state: .released, paths: ["Sources/A.swift"]),
            ]))
        #expect(overlapping.paths == ["Sources/B.swift"])
        #expect(SubagentLockWaitPresentation(summary: summary, lockEvents: []) == nil)
    }

    /// The card's whole claim is "this turn is waiting on workers", so with nothing running it
    /// must report inactive rather than describing a wave that has already landed.
    @Test func settledWorkIsInactive() {
        let progress = SubagentProgress.currentWave([
            worker("done", status: .finished, createdAt: 0),
            worker("failed", status: .error, createdAt: 10),
        ])
        #expect(!progress.isActive)
        #expect(progress.total == 0)
        #expect(progress.summary == "no subagents")
    }

    /// The wave is what's happening *now*: workers from earlier fan-outs in the same long-lived
    /// chat are excluded, so the card doesn't report "1 working · 40 done" for a wave of three.
    @Test func waveExcludesEarlierFanOuts() {
        let progress = SubagentProgress.currentWave([
            worker("old-1", status: .finished, createdAt: 0),
            worker("old-2", status: .finished, createdAt: 1),
            worker("new-1", status: .running, createdAt: 100),
            worker("new-2", status: .finished, createdAt: 101),
            worker("new-3", status: .running, createdAt: 102),
        ])
        #expect(progress.total == 3)
        #expect(progress.running == 2)
        #expect(progress.done == 1)
        #expect(progress.summary == "2 working · 1 done")
    }

    /// Reproduces the reported regression: a fan-out of five spawned together, where a
    /// concurrency cap means the fastest-launched siblings finish before the slowest ones even
    /// start. The card must keep reporting the whole wave ("2 of 5") rather than having its
    /// boundary chase whichever worker happens to still be running and drop the ones that
    /// already reported back ("0 of 2").
    @Test func waveSurvivesSiblingsSettlingOutOfLaunchOrder() {
        let progress = SubagentProgress.currentWave([
            worker("a", status: .finished, createdAt: 0),
            worker("b", status: .finished, createdAt: 1),
            worker("c", status: .running, createdAt: 2),
            worker("d", status: .running, createdAt: 3),
            worker("e", status: .running, createdAt: 4),
        ])
        #expect(progress.total == 5)
        #expect(progress.running == 3)
        #expect(progress.done == 2)
        #expect(progress.summary == "3 working · 2 done")
    }
}

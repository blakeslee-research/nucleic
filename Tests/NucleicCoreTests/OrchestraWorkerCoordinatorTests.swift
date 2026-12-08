import Foundation
import Testing

@testable import NucleicCore

@Suite("Orchestra worker coordinator")
struct OrchestraWorkerCoordinatorTests {
    private func worker(_ id: String) -> SessionID { SessionID(rawValue: id) }

    /// A completed worker surfaces as a `completed` event and drops out of `remaining_running`.
    @Test func superviseDrainsCompletedEvent() async {
        let coord = OrchestraWorkerCoordinator()
        let w = worker("w1")
        await coord.register(workerID: w, task: "scan")
        await coord.complete(workerID: w, model: "m", output: "done")

        let result = await coord.supervise()
        #expect(result.remainingRunning == 0)
        guard case .completed(let id, let task, _, let model, let output)? = result.events.first else {
            Issue.record("expected a completed event, got \(result.events)")
            return
        }
        #expect(id == w)
        #expect(task == "scan")
        #expect(model == "m")
        #expect(output == "done")
    }

    /// A worker's question surfaces to the supervisor, and the supervisor's reply resumes that exact
    /// worker with the answer. `supervise` blocks until the question arrives, so no polling is needed.
    @Test func askSurfacesQuestionAndReplyResumesTheWorker() async {
        let coord = OrchestraWorkerCoordinator()
        let w = worker("w1")
        await coord.register(workerID: w, task: "scan")

        let asked = Task { await coord.ask(workerID: w, question: "which path?") }

        let result = await coord.supervise()  // blocks until the question is raised
        guard case .question(let id, let task, _, let question)? = result.events.first else {
            Issue.record("expected a question event, got \(result.events)")
            return
        }
        #expect(id == w)
        #expect(task == "scan")
        #expect(question == "which path?")
        #expect(result.remainingRunning == 1)  // still running — parked awaiting the reply

        let replyResult = await coord.reply(workerID: w, reply: "the left one")
        #expect(replyResult == .ok())

        let answer = await asked.value
        #expect(answer == .answered("the left one"))
    }

    /// Teardown force-drains: a worker parked in `ask` is answered "unavailable" (so its call can
    /// unwind rather than hang), and teardown reports the worker as live so its run task gets
    /// cancelled by the caller.
    @Test func teardownAnswersPendingQuestionUnavailable() async {
        let coord = OrchestraWorkerCoordinator()
        let w = worker("w1")
        await coord.register(workerID: w, task: "scan")

        let asked = Task { await coord.ask(workerID: w, question: "wait for me?") }
        _ = await coord.supervise()  // ensure the question is registered before teardown

        let live = await coord.teardown()
        #expect(live.contains(w))

        let answer = await asked.value
        guard case .unavailable = answer else {
            Issue.record("expected .unavailable after teardown, got \(answer)")
            return
        }
    }

    // MARK: - Batches

    // MARK: - Monitor mode

    // MARK: - Reassignment

}

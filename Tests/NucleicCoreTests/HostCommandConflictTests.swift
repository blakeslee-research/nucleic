import Foundation
import Testing

@testable import NucleicCore

@Suite("Host-command conflict detection")
struct HostCommandConflictTests {

    // MARK: - similarity()

    // MARK: - conflicts()

    private let projectP = ProjectID(rawValue: "p")

    private func running(_ id: String, _ command: String, project: String = "p") -> RunningHostCommand {
        RunningHostCommand(
            sessionID: SessionID(rawValue: id), projectID: ProjectID(rawValue: project),
            title: "Session \(id)", command: command, startedAt: Date(timeIntervalSince1970: 0))
    }

    @Test func conflictsFindsSimilarRunningCommandAndNamesSession() {
        let running = [
            running("a", "swift build"),
            running("b", "cat notes.md"),
            running("c", "go build"),  // different toolchain, same project → still a build conflict
        ]
        let hits = HostCommandConflictDetector.conflicts(
            command: "swift build", sessionID: SessionID(rawValue: "me"), projectID: projectP,
            against: running)
        let ids = Set(hits.map(\.sessionID))
        #expect(ids == [SessionID(rawValue: "a"), SessionID(rawValue: "c")])
        // Each conflict carries the other session's title + command for the in-chat prompt.
        let a = hits.first { $0.sessionID == SessionID(rawValue: "a") }
        #expect(a?.sessionTitle == "Session a")
        #expect(a?.command == "swift build")
        #expect(a?.reason.isEmpty == false)
    }

    // MARK: - queuedWaiterMayClaim() (FIFO wait)

    private func queued(_ id: String, _ command: String, project: String = "p") -> QueuedHostCommand {
        QueuedHostCommand(
            sessionID: SessionID(rawValue: id), projectID: ProjectID(rawValue: project),
            command: command, enqueuedAt: Date(timeIntervalSince1970: 0))
    }

    private func mayClaim(
        _ id: String, _ command: String,
        running: [RunningHostCommand], queue: [QueuedHostCommand], project: String = "p"
    ) -> Bool {
        HostCommandConflictDetector.queuedWaiterMayClaim(
            sessionID: SessionID(rawValue: id), command: command,
            projectID: ProjectID(rawValue: project), running: running, queue: queue)
    }

    @Test func waiterBlockedWhileTwinStillRunning() {
        // The whole point of Wait: don't claim while the conflicting command is still on the host.
        let running = [running("a", "swift build")]
        let queue = [queued("me", "swift test")]
        #expect(!mayClaim("me", "swift test", running: running, queue: queue))
    }

    @Test func waitersProceedInFifoOrder() {
        // Two contending builds both waiting, nothing running: only the front of the queue may claim;
        // the one behind holds until the leader has taken (and later released) the slot.
        let queue = [queued("first", "swift build"), queued("second", "cargo build")]
        #expect(mayClaim("first", "swift build", running: [], queue: queue))
        #expect(!mayClaim("second", "cargo build", running: [], queue: queue))
    }

}

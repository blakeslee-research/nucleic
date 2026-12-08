import Foundation
import Testing

@testable import NucleicCore

/// Activity lines (`NoteActivity`): a present-progressive transcript line ("Suspending the macOS
/// VM…") must switch to past tense once its activity is over — rewritten in place by its finished
/// note, or settled to its declared past form by the next turn boundary when no finished note ever
/// arrives — and the incremental projector must agree with the one-shot fold on every prefix.
@Suite struct TranscriptActivityLineTests {
    typealias Stream = IncrementalTranscriptProjectionTests.Stream

    static func notes(_ items: [TranscriptItem]) -> [NoteEvent] {
        items.compactMap {
            guard case .event(let event) = $0, case .note(let note) = event.kind else { return nil }
            return note
        }
    }

    // MARK: - Settling

    // MARK: - Incremental equivalence

    @Test func incrementalProjectionMatchesAcrossActivities() {
        let s = Stream()
        s.started()
        for i in 0..<6 {
            s.user("u\(i)", "turn \(i)")
            s.textFinal("pre\(i)", "on it")
            s.toolStart("t\(i)", MCPApprovalServer.qualifiedMacVMControlToolName)
            s.toolComplete("t\(i)", MCPApprovalServer.qualifiedMacVMControlToolName)
            s.activityStarted(
                "life\(i)", "Suspending the macOS VM…", settled: "Suspended the macOS VM.",
                narratesTool: true)
            s.textFinal("mid\(i)", "waiting")
            if i % 3 != 2 { s.activityFinished("life\(i)", "Suspended the macOS VM.") }
            s.result("t\(i)")
            // An activity left open across the tool's result and later prose, settled only by
            // the boundary on every third turn.
            s.activityStarted("run\(i)", "Running in the Linux VM: ls", settled: "Ran in the Linux VM: ls")
            for j in 0..<3 {
                s.toolStart("b\(i)-\(j)", "Bash", .object(["command": .string("echo \(j)")]))
                s.toolComplete("b\(i)-\(j)", "Bash", .object(["command": .string("echo \(j)")]))
                s.result("b\(i)-\(j)")
                s.textFinal("m\(i)-\(j)", "step \(j)")
            }
            if i % 3 == 0 { s.activityFinished("run\(i)", "Ran (exit 1) in the Linux VM: ls") }
            if i % 2 == 0 { s.turn() } else { s.finished() }
        }
        // An activity that opens after the run ended (autoship) and closes on the next message.
        s.activityStarted("ship", "Autoship: merging into dev…", settled: "Autoship: merge into dev ended.")
        s.user("late", "anything else?")
        s.textFinal("bye", "no")
        s.turn()
        IncrementalTranscriptProjectionTests().assertEquivalent(s.events)
    }

    // MARK: - Wire

    // MARK: - Every in-progress line is an activity line
}

extension IncrementalTranscriptProjectionTests.Stream {
    func activityStarted(_ id: String, _ text: String, settled: String, narratesTool: Bool = false) {
        add(.note(.activityStarted(
            id: id, text: text, settledText: settled, icon: "hourglass", narratesTool: narratesTool)))
    }

    func activityFinished(_ id: String, _ text: String, vmMonitor: Bool = false) {
        add(.note(NoteEvent(
            text: text, vmMonitor: vmMonitor, activity: NoteActivity(id: id, phase: .finished))))
    }
}

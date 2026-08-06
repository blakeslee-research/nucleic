import Foundation

/// Bridges a blocking edit gate across agent-turn boundaries. A lock request may outlive the
/// provider tool call that initiated it (Codex's managed hook has a bounded deadline, and any
/// provider may end its turn while the host is still queued). In that case a later lock grant has
/// nobody left to answer unless the native conversation is explicitly resumed.
///
/// The monitor is attempt-scoped rather than session-scoped: providers can retry a timed-out call
/// while the first request remains queued. `turnStopped` marks every attempt which was live at that
/// exact turn boundary; `finish` wakes only a marked attempt which actually received a grant.
actor LockWaitRecoveryMonitor {
    static let shared = LockWaitRecoveryMonitor()

    struct Attempt: Sendable {
        let id: UUID
        let sessionID: SessionID
        let task: String
        let files: [String]
    }

    private final class WeakController: @unchecked Sendable {
        weak var value: SessionController?
        init(_ value: SessionController) { self.value = value }
    }

    private var attempts: [UUID: Attempt] = [:]
    private var attemptsBySession: [SessionID: Set<UUID>] = [:]
    private var stopped: Set<UUID> = []
    private var controllers: [SessionID: WeakController] = [:]
    private var waking: Set<SessionID> = []

    func register(_ controller: SessionController, sessionID: SessionID) {
        controllers[sessionID] = WeakController(controller)
    }

    func unregister(_ sessionID: SessionID) {
        controllers[sessionID] = nil
        for id in attemptsBySession.removeValue(forKey: sessionID) ?? [] {
            attempts[id] = nil
            stopped.remove(id)
        }
        waking.remove(sessionID)
    }

    func begin(sessionID: SessionID, task: String, files: [String]) -> Attempt {
        let attempt = Attempt(
            id: UUID(), sessionID: sessionID, task: task,
            files: Array(Set(files)).sorted())
        attempts[attempt.id] = attempt
        attemptsBySession[sessionID, default: []].insert(attempt.id)
        return attempt
    }

    /// Called while ingesting `runFinished`, before observers classify or tear down the turn.
    /// True makes that event a structural background wait, reusing the monitor lifecycle/UI.
    func turnStopped(sessionID: SessionID) -> Bool {
        guard let ids = attemptsBySession[sessionID], !ids.isEmpty else { return false }
        stopped.formUnion(ids)
        return true
    }

    /// Retire one gate call. A stopped, granted call fires one silent continuation. Concurrent
    /// retries drain safely: `waking` lets the first grant claim the restart before suspending, and
    /// the controller becomes running before another attempt can claim a later restart.
    func finish(_ attempt: Attempt, outcome: ArbitrationOutcome) async {
        attempts[attempt.id] = nil
        attemptsBySession[attempt.sessionID]?.remove(attempt.id)
        if attemptsBySession[attempt.sessionID]?.isEmpty == true {
            attemptsBySession[attempt.sessionID] = nil
        }
        let ended = stopped.remove(attempt.id) != nil
        guard ended, outcome.resolution == .proceed,
              !waking.contains(attempt.sessionID),
              let controller = controllers[attempt.sessionID]?.value
        else { return }
        waking.insert(attempt.sessionID)
        defer { waking.remove(attempt.sessionID) }

        let fileList = Self.pathList(attempt.files)
        let intent = attempt.task.trimmingCharacters(in: .whitespacesAndNewlines)
        let taskLine = intent.isEmpty ? "" : " The interrupted operation was: \(intent)."
        var prompt = "[Nucleic lock monitor] Access is now available for \(fileList). Your previous "
            + "turn stopped while its edit was waiting for this lock.\(taskLine) Re-read the files "
            + "because another agent may have changed them, then continue from where you left off "
            + "and apply the intended edit. The lock is already held for this session."
        if let notice = outcome.refreshNotice, !notice.isEmpty {
            prompt += "\n\nThe parent advanced while you waited:\n\(notice)"
        }
        await controller.note(
            "Lock available on \(fileList) — restarting the stopped turn to apply its pending edit.",
            icon: "play.circle")
        try? await controller.sendInputAfterCurrentRun(
            AgentInput(text: prompt), echoToTranscript: false)
    }

    private static func pathList(_ paths: [String]) -> String {
        let names = paths.map { ($0 as NSString).lastPathComponent }
        return names.count <= 3
            ? names.joined(separator: ", ")
            : "\(names.prefix(3).joined(separator: ", ")) +\(names.count - 3) more"
    }
}

import Foundation
import HydrangeaProtocol

/// One composer's view of what each Intelligence rail stop resolves to, asked of the host.
///
/// The phone used to preview from the projected catalog: it classified the draft with the shared
/// heuristic and looked the purpose up in a flat table. That table is resolved without a chat's
/// backend lane, and the heuristic is not the host's classifier, so the route line could name a
/// model the host would never pick. Many stops often showed the same fallback model. A host that
/// advertises `canPreviewIntelligence` now answers per context with its own router
/// (`ClientMsg.previewIntelligence`), and this model holds that answer for one composer.
///
/// The rules:
/// - **Newest context wins.** Every context change supersedes the request in flight, and an answer
///   is applied only if it belongs to the latest request, so a slow reply can't overwrite the
///   ladder of the draft now on screen.
/// - **Drafts are debounced; chats aren't.** Typing sends one request per pause, not per
///   keystroke. An open chat's ladder depends on the chat, not the draft, so it is asked at once.
/// - **Pending is honest.** While the host hasn't answered for the current context, `isPending` is
///   true and the route line shows its skeleton instead of a stale or guessed pair.
/// - **Never stuck.** An error or a missing answer ends the wait with `failed` set, and the
///   composer falls back to the projected catalog.
@MainActor
final class IntelligencePreviewModel: ObservableObject {
    /// The host's answer for the current context, if it has arrived.
    @Published private(set) var preview: WireIntelligencePreview?
    /// A request for the current context is in flight (or debouncing).
    @Published private(set) var isPending = false
    /// The host couldn't answer the current context. The caller falls back to its own estimate.
    @Published private(set) var failed = false

    /// How long typing must pause before a draft is sent for routing.
    static let draftDebounce: Duration = .milliseconds(350)
    /// How long to wait for an answer before giving up on it. With the host's cloud
    /// classification lane on, classifying can legitimately take several seconds.
    static let answerTimeout: Duration = .seconds(15)

    private var contextKey: String?
    private var requestID: String?
    private var work: Task<Void, Never>?
    private weak var store: RemoteStore?

    /// Point the model at a context. `refresh` is folded into the key: anything that changes the
    /// host's answer without changing the context (a new catalog push, a chat's model moving)
    /// asks again. A nil context (empty draft, `/override` in charge, no capable host) clears the
    /// preview and asks nothing.
    func update(
        store: RemoteStore, prompt: String?, session: SessionID?, project: ProjectID?,
        refresh: String = ""
    ) {
        self.store = store
        let trimmed = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasContext = session != nil || !trimmed.isEmpty
        guard hasContext, store.hostPreviewsIntelligence(session: session, project: project) else {
            reset()
            return
        }
        let key = "\(session?.rawValue ?? "-")|\(project?.rawValue ?? "-")|\(refresh)|"
            + (session == nil ? trimmed : "")
        guard key != contextKey else { return }
        contextKey = key
        supersede()
        isPending = true
        failed = false
        // A chat's ladder doesn't depend on the keystrokes, so only a draft waits for a pause.
        // The current preview stays in place until the answer for the new context lands;
        // `isPending` is what tells the UI it's stale.
        let debounce = session == nil ? Self.draftDebounce : .zero
        work = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
                guard !Task.isCancelled else { return }
            }
            self?.send(prompt: trimmed, session: session, project: project, key: key)
        }
    }

    /// The host's route at a stop, or nil while pending, failed, or not sent.
    func route(level: Int) -> WireIntelligenceCatalog.Route? {
        guard !isPending, !failed else { return nil }
        return preview?.route(level: level)
    }

    /// Forget everything and stop waiting (the composer closed, or the context went away).
    func reset() {
        supersede()
        contextKey = nil
        preview = nil
        isPending = false
        failed = false
    }

    private func send(prompt: String, session: SessionID?, project: ProjectID?, key: String) {
        guard let store, key == contextKey else { return }
        let id = store.requestIntelligencePreview(
            prompt: prompt, session: session, project: project
        ) { [weak self] answer in
            self?.receive(answer, key: key)
        }
        guard let id else {
            // The host went away between the check and the send.
            finish(nil, key: key)
            return
        }
        requestID = id
        work = Task { [weak self] in
            try? await Task.sleep(for: Self.answerTimeout)
            guard !Task.isCancelled, let self, self.requestID == id else { return }
            store.cancelIntelligencePreview(id)
            self.finish(nil, key: key)
        }
    }

    private func receive(_ answer: WireIntelligencePreview, key: String) {
        guard answer.requestID == requestID, key == contextKey else { return }
        work?.cancel()
        work = nil
        finish(answer.error == nil && !answer.routes.isEmpty ? answer : nil, key: key)
    }

    private func finish(_ answer: WireIntelligencePreview?, key: String) {
        guard key == contextKey else { return }
        requestID = nil
        isPending = false
        if let answer {
            preview = answer
            failed = false
        } else {
            preview = nil
            failed = true
        }
    }

    private func supersede() {
        work?.cancel()
        work = nil
        if let requestID { store?.cancelIntelligencePreview(requestID) }
        requestID = nil
    }
}

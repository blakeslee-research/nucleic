import Foundation
import NucleicCore

/// What a dismissed floating new-chat composer (⌘N / ⌘⇧N) left behind, kept for a short grace
/// period so a mis-aimed click on the veil or a reflexive Escape doesn't destroy a typed prompt:
/// reopen the panel within the window and the words (and anything staged with them) are still
/// there; come back later and it opens fresh, as it always did.
///
/// A single shared instance rather than an environment value, matching `PromptStash` — the panel
/// is re-created from scratch on every request (`NewChatComposerPresenter` keys it by request id),
/// so the surviving contents have to live outside the view tree. Deliberately in-memory only: this
/// is a few seconds of accident insurance, not the stash (⬇︎), which is where a prompt goes to be
/// kept.
///
/// The open composer mirrors itself here on every edit, because the panel can be dismissed from
/// the overlay around it (the veil click, the cancel-action button) where the composer's own
/// staged attachments aren't reachable. `beginHold()` then starts the countdown from that mirror.
@MainActor
final class NewChatComposerHoldover {
    static let shared = NewChatComposerHoldover()

    /// How long dismissed contents stay recoverable.
    static let lifetime: TimeInterval = 60

    struct Contents: Equatable {
        var text: String = ""
        var attachments: [ComposerAttachment] = []
        var purposeOverride: PromptPurpose?
        var intelligenceLevelOverride: IntelligenceLevel?

        var isEmpty: Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        }
    }

    private var contents = Contents()
    /// When the held contents stop being offered. `nil` while the panel is open — a composer on
    /// screen owns its own draft and nothing is counting down against it.
    private var expiresAt: Date?
    /// Drops the contents at expiry so staged media isn't held past its usefulness. The `resume`
    /// clock check is the authority; this only reclaims memory.
    private var expiryTask: Task<Void, Never>?

    private let lifetime: TimeInterval
    private let now: () -> Date

    init(lifetime: TimeInterval = NewChatComposerHoldover.lifetime,
         now: @escaping () -> Date = Date.init) {
        self.lifetime = lifetime
        self.now = now
    }

    /// Whether anything is still recoverable right now — the panel's contents survived a
    /// dismissal and the grace period hasn't run out.
    var hasHeldContents: Bool { !contents.isEmpty && !hasExpired }

    /// Mirror the open composer's contents. Never restarts the countdown: while the panel is up
    /// there isn't one, and after it closes nothing is left to call this.
    func update(
        text: String, attachments: [ComposerAttachment],
        purposeOverride: PromptPurpose? = nil,
        intelligenceLevelOverride: IntelligenceLevel? = nil
    ) {
        contents = Contents(
            text: text, attachments: attachments,
            purposeOverride: purposeOverride,
            intelligenceLevelOverride: intelligenceLevelOverride)
    }

    /// The panel was dismissed without starting a chat: hold what's mirrored for `lifetime`.
    /// Empty contents are simply dropped — there's nothing to protect and the next open should
    /// not have to reason about a stale hold.
    func beginHold() {
        expiryTask?.cancel()
        expiryTask = nil
        guard !contents.isEmpty else {
            contents = Contents()
            expiresAt = nil
            return
        }
        expiresAt = now().addingTimeInterval(lifetime)
        expiryTask = Task { [lifetime] in
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled else { return }
            self.clear()
        }
    }

    /// The panel opened again: take back anything still within the grace period, and stop
    /// counting down against it (the composer owns it once more). Returns `nil` when nothing was
    /// held or the hold has lapsed, leaving the caller with a fresh composer.
    func resume() -> Contents? {
        expiryTask?.cancel()
        expiryTask = nil
        guard !contents.isEmpty, !hasExpired else {
            clear()
            return nil
        }
        expiresAt = nil
        return contents
    }

    /// Forget the held contents outright — a chat started from them, so they're spent.
    func clear() {
        expiryTask?.cancel()
        expiryTask = nil
        contents = Contents()
        expiresAt = nil
    }

    private var hasExpired: Bool {
        guard let expiresAt else { return false }
        return now() >= expiresAt
    }
}

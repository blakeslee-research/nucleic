import SwiftUI
import AppKit
import Observation

/// One prompt the user set aside from a composer. Codable so the whole stash round-trips
/// through `UserDefaults` — a stashed prompt is work you meant to send, so it has to
/// survive a quit as reliably as a draft does.
struct StashedPrompt: Identifiable, Codable, Equatable {
    var id: UUID
    var text: String
    var stashedAt: Date
    /// Where it came from — the project/chat name, or "New chat" — shown as the row's
    /// subtitle so a stash gathered across several chats still tells you what's what.
    var origin: String?

    init(id: UUID = UUID(), text: String, stashedAt: Date = Date(), origin: String? = nil) {
        self.id = id
        self.text = text
        self.stashedAt = stashedAt
        self.origin = origin
    }

    /// First non-blank line, for the popover row's title.
    var headline: String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? text
    }

    /// Whether there's more to the prompt than the headline row shows.
    var isMultiline: Bool { text.contains("\n") }
}

/// The prompt stash: prompts the user set aside from a composer (the ⬆︎ button beside
/// send) to pull back into *any* composer later — the same chat, a different chat, or the
/// ⌘N/⌘⇧N new-chat panel.
///
/// App-wide and persisted to `UserDefaults` as JSON, in the shape of `PanelLayoutStore`.
/// A single shared instance rather than an environment value because the composers that
/// use it live in three different window scenes (main window, floating panel, scratch chat
/// window), only one of which inherits the root view's environment.
@MainActor
@Observable
final class PromptStash {
    static let shared = PromptStash()

    /// Newest first — the order the popover lists them in.
    private(set) var prompts: [StashedPrompt] = []

    /// Upper bound on how many prompts are kept; stashing past it drops the oldest. A
    /// stash is a short-term holding pen, not an archive.
    static let capacity = 100

    private let defaults: UserDefaults
    private static let storageKey = "nucleic.composer.stash"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode([StashedPrompt].self, from: data) {
            prompts = stored
        }
    }

    var isEmpty: Bool { prompts.isEmpty }
    var count: Int { prompts.count }

    /// Set a prompt aside. Blank text is ignored (the button is disabled then anyway), and
    /// re-stashing text that's already in the stash moves that entry to the top rather than
    /// piling up duplicates. Returns whether anything was stashed, so the caller only clears
    /// its composer when the text actually landed.
    @discardableResult
    func stash(_ text: String, origin: String? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        prompts.removeAll { $0.text == trimmed }
        prompts.insert(StashedPrompt(text: trimmed, origin: origin), at: 0)
        if prompts.count > Self.capacity { prompts.removeLast(prompts.count - Self.capacity) }
        persist()
        return true
    }

    /// Take a prompt back out — it leaves the stash and goes to the composer that asked.
    @discardableResult
    func pull(_ id: UUID) -> String? {
        guard let index = prompts.firstIndex(where: { $0.id == id }) else { return nil }
        let prompt = prompts.remove(at: index)
        persist()
        return prompt.text
    }

    func remove(_ id: UUID) {
        prompts.removeAll { $0.id == id }
        persist()
    }

    func clear() {
        prompts.removeAll()
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(prompts) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// The ⬆︎ button that stashes what's in the composer. Sits directly above the send
/// (⌘Return) button in every composer, sized to the same column width so the two read as
/// one control stack.
struct PromptStashButton: View {
    /// Whether there's stashable text in the composer right now.
    var isEnabled: Bool
    /// Stash the composer's text and clear it. The host owns the draft, so it does both.
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: 12, weight: .semibold))
                // Match the send glyph's footprint so enabling/disabling can't shift the
                // column, and give the arrow a comfortable click target.
                .frame(height: 16)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help("Stash this prompt (⌘⇧S) — sets it aside without sending; pull it back into any composer from the stash below.")
        .keyboardShortcut("s", modifiers: [.command, .shift])
    }
}

/// The stash itself: a small tray button that sits with the composer's controls row and
/// opens a list of set-aside prompts. Clicking one pulls it into *this* composer. Hidden
/// while the stash is empty — there's nothing to pull, and the ⬆︎ button above the send
/// key is what puts the first prompt in it.
struct PromptStashTray: View {
    var accent: Color
    /// Hand a pulled prompt to the composer. The prompt has already left the stash.
    var onPull: (String) -> Void

    @State private var showing = false
    private let stash = PromptStash.shared

    var body: some View {
        if !stash.isEmpty {
            Button { showing.toggle() } label: {
                Label {
                    Text("Stash \(stash.count)")
                } icon: {
                    Image(systemName: "tray.full")
                        .frame(width: 16, height: 16)
                }
                .foregroundStyle(accent)
            }
            .buttonStyle(.bordered)
            .fixedSize()
            .help("Prompts you've set aside. Click to pull one back into this composer.")
            .popover(isPresented: $showing, arrowEdge: .bottom) { list }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Stashed prompts").font(.headline)
                Spacer()
                Button("Clear All") { stash.clear(); showing = false }
                    .buttonStyle(.link)
                    .font(.callout)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(stash.prompts) { prompt in
                        row(prompt)
                        if prompt.id != stash.prompts.last?.id { Divider() }
                    }
                }
            }
            .frame(maxHeight: 320)
        }
        .frame(width: 360)
    }

    private func row(_ prompt: StashedPrompt) -> some View {
        Button {
            guard let text = stash.pull(prompt.id) else { return }
            showing = false
            onPull(text)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(prompt.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text(prompt.stashedAt, format: .relative(presentation: .named))
                    if let origin = prompt.origin, !origin.isEmpty {
                        Text("· \(origin)").lineLimit(1)
                    }
                    if prompt.isMultiline {
                        Text("· more…")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(prompt.text)
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prompt.text, forType: .string)
            }
            Button("Delete", role: .destructive) { stash.remove(prompt.id) }
        }
    }
}

/// Append a pulled prompt to a composer's draft. Typed text is never overwritten — a pull
/// into a composer you've already started writing in lands below what's there, separated by
/// a blank line.
@MainActor
func appendPulledPrompt(_ pulled: String, to draft: inout String) {
    let existing = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    draft = existing.isEmpty ? pulled : existing + "\n\n" + pulled
}

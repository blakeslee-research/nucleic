import Foundation

/// The structured header on a prompt Nucleic wrote *for* the user when it handed a pull request to
/// a chat — "New Chat → Review This PR" and "Address in chat…" on a review thread.
///
/// Those prompts are generated Markdown, sent automatically, and long: a diff hunk, a file
/// manifest, several quoted comments. Rendered as an ordinary right-aligned user bubble they read
/// as a wall of text the user never typed, so the transcript renders them as a pull-request card
/// instead. This is what tells the card it's looking at one.
///
/// Detection is an explicit marker line rather than a parse of the prose: the generators are free
/// to reword without silently falling back to a bubble, and a message that merely *looks* like a
/// handoff can never be mistaken for one. The marker is an HTML comment — invisible once the body
/// is rendered as Markdown, and harmless in the model's context, where it reads as a label for the
/// facts below it.
///
/// App-domain, so it lives in NucleicCore rather than in the Hydrangea SDK's protocol module (since
/// the Phase 8 cutover). The iOS remote keeps its own decode-only copy
/// (`ios/NucleicRemote/NucleicRemote/PullRequests/PullRequestTypes.swift`), and each side renders its
/// own card (Mac `PullRequestHandoffCard`, iOS `PullRequestHandoffCard`); keep the two in sync by hand.
public struct PullRequestHandoff: Codable, Equatable, Sendable {
    /// Which handoff wrote the prompt. Drives the card's icon and title; the body below the marker
    /// is what actually says it.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// "New Chat → Review This PR".
        case review
        /// "New Chat → Address Review Feedback".
        case addressFeedback
        /// "Address in chat…" on one review thread.
        case reviewThread
    }

    public var kind: Kind
    public var number: Int
    public var title: String
    public var headRef: String
    public var baseRef: String
    /// The pull request on the web, when the payload carried one.
    public var url: String?
    /// The head commit the handoff was taken against. This is what anchors anything the chat
    /// produces back to a specific state of the branch — review comments the agent files are
    /// pinned to it, and go stale when the PR is pushed to. `nil` on markers written before this
    /// field existed, and on a payload that carried no SHA.
    public var headSHA: String?
    /// The pull request's author.
    public var author: String?
    /// `path:line` (or bare `path` when the thread has no resolvable line) — `.reviewThread` only.
    public var location: String?
    /// Logins quoted in a `.reviewThread` handoff, in order and deduplicated. Empty otherwise.
    public var participants: [String]

    public init(
        kind: Kind, number: Int, title: String, headRef: String, baseRef: String,
        url: String? = nil, headSHA: String? = nil, author: String? = nil, location: String? = nil,
        participants: [String] = []
    ) {
        self.kind = kind
        self.number = number
        self.title = title
        self.headRef = headRef
        self.baseRef = baseRef
        self.url = url
        self.headSHA = headSHA
        self.author = author
        self.location = location
        self.participants = participants
    }

    // MARK: Marker

    private static let markerPrefix = "<!-- nucleic:pr-handoff "
    private static let markerSuffix = " -->"

    /// The marker line a generator puts at the very top of the prompt. Single-line by
    /// construction — the JSON has no newlines — so `split` needs only to look at the first line.
    public func markerLine() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self),
              let json = String(data: data, encoding: .utf8)
        else { return "" }
        return Self.markerPrefix + json + Self.markerSuffix
    }

    /// The prompt `body` with this handoff's marker above it. Returns `body` untouched when the
    /// marker couldn't be encoded, so a card that can't be described still sends its prompt.
    public func prefixed(_ body: String) -> String {
        let marker = markerLine()
        return marker.isEmpty ? body : marker + "\n" + body
    }

    /// Split a sent message into its handoff header and the prompt below it, or `nil` when the
    /// message isn't a handoff — every ordinary message, and every message written by a build that
    /// predates the marker, so those keep rendering as bubbles.
    ///
    /// The marker only counts on the **first** line: a message that merely quotes one (an agent
    /// echoing this very file, say) is not a handoff.
    public static func split(_ message: String) -> (handoff: PullRequestHandoff, body: String)? {
        let firstLineEnd = message.firstIndex(of: "\n") ?? message.endIndex
        let firstLine = message[..<firstLineEnd].trimmingCharacters(in: .whitespaces)
        guard firstLine.hasPrefix(markerPrefix), firstLine.hasSuffix(markerSuffix) else {
            return nil
        }
        let json = firstLine.dropFirst(markerPrefix.count).dropLast(markerSuffix.count)
        guard let data = json.data(using: .utf8),
              let handoff = try? JSONDecoder().decode(PullRequestHandoff.self, from: data)
        else { return nil }
        let rest = firstLineEnd == message.endIndex
            ? "" : String(message[message.index(after: firstLineEnd)...])
        return (handoff, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The message with any handoff marker removed — for the readers that want the prose and not
    /// the card (session naming, search excerpts). Identity for an ordinary message.
    public static func strip(_ message: String) -> String {
        split(message)?.body ?? message
    }
}

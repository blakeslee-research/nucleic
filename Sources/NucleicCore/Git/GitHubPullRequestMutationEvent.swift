import Foundation

/// One locally-observed write that can change an open pull-request detail page.
///
/// Native GitHub actions publish `.started` before their request leaves Nucleic, followed by a
/// terminal phase. Agent-run `gh` commands are observed only after the process exits, so they
/// publish the terminal phase directly. The detail view uses this stream to render the one useful
/// optimistic payload we can know without another read (a `gh pr comment --body …`) and to keep
/// refreshing until GitHub's eventually-consistent read endpoints catch up.
public struct GitHubPullRequestMutationEvent: Identifiable, Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case started
        case succeeded
        case failed
    }

    /// Identifies this publication. A mutation emits more than one event with distinct event ids.
    public let id: UUID
    /// Stable across the started and terminal events for one native mutation.
    public let mutationID: UUID
    /// Monotonic within one `AppStore`, so a view can consume a burst without losing coalesced
    /// Observation updates.
    public let sequence: UInt64
    public let root: String
    /// `nil` when a mutating `gh api` call or branch-inferred `gh pr` command cannot name its PR.
    /// Such an event still refreshes any open PR page for the same repository.
    public let number: Int?
    /// `GhCommandSummary`'s normalized operation kind, or a more specific native API kind.
    public let kind: String
    /// Available for a literal `pr comment --body` and Nucleic's native comment composer.
    public let issueCommentBody: String?
    public let phase: Phase
    public let startedAt: Date

    public init(
        id: UUID = UUID(),
        mutationID: UUID,
        sequence: UInt64,
        root: String,
        number: Int?,
        kind: String,
        issueCommentBody: String? = nil,
        phase: Phase,
        startedAt: Date
    ) {
        self.id = id
        self.mutationID = mutationID
        self.sequence = sequence
        self.root = root
        self.number = number
        self.kind = kind
        self.issueCommentBody = issueCommentBody
        self.phase = phase
        self.startedAt = startedAt
    }
}

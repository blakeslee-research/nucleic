import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The typed surface of Nucleic's GitHub REST client: the repo identifier every call is addressed
// by, the error vocabulary callers switch on, and the DTOs the endpoints decode into.
//
// Two rules hold throughout, both inherited from the rest of NucleicCore:
//
//   • **Explicit `CodingKeys`.** GitHub's JSON is snake_case; the repo does not use
//     `.convertFromSnakeCase` (a decoder-wide strategy silently reshapes every key, including the
//     ones that are already camelCase), so each DTO spells its mapping out.
//   • **Everything non-essential is Optional.** These types are decoded from a service that adds
//     and omits fields per endpoint — a PR in a list response carries no `mergeable`, a repo the
//     token can't administer carries no `permissions`. A missing field must degrade the value, not
//     fail the request.
//
// Field coverage is deliberately lean: what a PR list/detail view, a checks strip, and an Actions
// runs list actually render. Anything else is a decode away when a caller needs it.

// MARK: - Repo identity

/// The forge family a parsed git remote belongs to.
///
/// Only ``github`` has a rich API client today. Keeping the host on ``unknown(host:)`` makes the
/// unsupported case useful to UI now, while leaving one explicit switch for future Gitea, GitLab,
/// and GitHub Enterprise endpoint implementations.
public enum ForgeKind: Sendable, Equatable, Hashable, Codable {
    case github
    case unknown(host: String)

    /// Whether Nucleic's current ``GitHubAPIClient`` can address this forge.
    public var supportsGitHubAPI: Bool {
        if case .github = self { return true }
        return false
    }
}

/// A forge host plus its `owner/name` repository path.
///
/// Parsing lives in ``from(remoteURL:)`` rather than at each call site so a project's stored git
/// remote (https, scp-style, or ssh) resolves to the same identity regardless of how it was cloned.
public struct GitHubRepoID: Sendable, Equatable, Hashable, Codable {
    /// Canonical lowercase host. `www.github.com` is normalized to `github.com` so existing GitHub
    /// identities remain equal regardless of which spelling appeared in the remote.
    public let host: String
    /// A port explicitly present in a URL-style remote. SCP-style remotes have no port syntax.
    public let port: Int?
    public let owner: String
    public let name: String

    /// Source-compatible with the original GitHub-only identity initializer.
    public init(owner: String, name: String, host: String = "github.com", port: Int? = nil) {
        let normalizedHost = host.lowercased()
        self.host = normalizedHost == "www.github.com" ? "github.com" : normalizedHost
        self.port = port
        self.owner = owner
        self.name = name
    }

    /// Rich GitHub support is intentionally narrower than remote recognition.
    public var kind: ForgeKind {
        host == "github.com" ? .github : .unknown(host: host)
    }

    /// `owner/name`, the form GitHub's API paths and error messages use.
    public var fullName: String { "\(owner)/\(name)" }

    /// The repo's web URL, derived from the remote's host rather than assuming github.com.
    public var htmlURL: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port
        components.path = "/\(owner)/\(name)"
        return components.url
    }

    /// Resolve a git remote URL to a forge repo identity, or `nil` when it has no host/owner/repo.
    ///
    /// Accepts every form a `git remote -v` can hold for github.com:
    ///
    ///     https://github.com/owner/repo(.git)(/)
    ///     git@github.com:owner/repo.git            (scp-style)
    ///     ssh://git@github.com/owner/repo(.git)
    ///
    /// The normalization mirrors ``TransferGitProbe/normalizeRemote(_:)`` — strip the scheme, any
    /// `user@`, the `.git` suffix, and trailing slashes — with one deliberate difference: the
    /// **owner and repo case are preserved**. `normalizeRemote` lowercases so two clones of one repo
    /// compare equal, which is right for identity comparison but wrong here: these strings go back
    /// out in API paths and user-visible labels, and GitHub echoes the canonical casing. Only the
    /// *host* is normalized case-insensitively. Non-GitHub hosts remain recognized identities, but
    /// their ``kind`` prevents them from being addressed against api.github.com.
    public static func from(remoteURL: String) -> GitHubRepoID? {
        let remote = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remote.isEmpty else { return nil }

        let host: String
        let port: Int?
        var path: String

        // scp-like syntax: git@host:path. Guard on `@` preceding `:` so a URL scheme is never
        // mistaken for the separator. A port belongs in ssh://git@host:2222/owner/repo instead.
        if !remote.contains("://"), let colon = remote.firstIndex(of: ":"),
           let at = remote.firstIndex(of: "@"), at < colon {
            host = String(remote[remote.index(after: at)..<colon])
            port = nil
            path = String(remote[remote.index(after: colon)...])
        } else if remote.contains("://") {
            guard let components = URLComponents(string: remote),
                  let parsedHost = components.host, !parsedHost.isEmpty
            else { return nil }
            host = parsedHost
            port = components.port
            path = components.path
        } else {
            // Normalized remotes from TransferGitProbe arrive as host/owner/repo with no scheme.
            var bare = remote
            if let hash = bare.firstIndex(of: "#") { bare = String(bare[..<hash]) }
            if let query = bare.firstIndex(of: "?") { bare = String(bare[..<query]) }
            guard let slash = bare.firstIndex(of: "/") else { return nil }
            let authority = String(bare[..<slash])
            path = String(bare[bare.index(after: slash)...])
            if let colon = authority.lastIndex(of: ":"),
               let parsedPort = Int(authority[authority.index(after: colon)...]) {
                host = String(authority[..<colon])
                port = parsedPort
            } else {
                host = authority
                port = nil
            }
        }

        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, !host.isEmpty else { return nil }
        let owner = parts[0], name = parts[1]
        guard !owner.isEmpty, !name.isEmpty else { return nil }
        return GitHubRepoID(owner: owner, name: name, host: host, port: port)
    }

    private enum CodingKeys: String, CodingKey { case host, port, owner, name }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            owner: try values.decode(String.self, forKey: .owner),
            name: try values.decode(String.self, forKey: .name),
            host: try values.decodeIfPresent(String.self, forKey: .host) ?? "github.com",
            port: try values.decodeIfPresent(Int.self, forKey: .port))
    }
}

/// Additive forge-neutral spelling for new call sites; existing GitHub APIs keep their stable name.
public typealias ForgeRepoID = GitHubRepoID

// MARK: - Errors

/// Everything a ``GitHubAPIClient`` call can fail with. Typed rather than stringly so callers can
/// react: `.notAuthenticated`/`.unauthorized` drive the "sign in" affordance, `.rateLimited` tells
/// the polling layer when to come back, `.notMergeable` is a UI state rather than an error banner.
public enum GitHubAPIError: Error, CustomStringConvertible, Equatable {
    /// No token in ``GitHubCredentialStore`` — the caller should offer sign-in, not retry.
    case notAuthenticated
    /// A git remote that isn't a github.com repo, so there's nothing to address.
    case invalidRepoRemote(String)
    /// HTTP 401: GitHub rejected the token itself (revoked, expired, or from a deleted OAuth App).
    /// Distinct from ``notAuthenticated`` — a token *was* sent — so a caller can clear the
    /// signed-in flag and the stored credential instead of silently retrying with a dead token.
    case unauthorized(String)
    /// HTTP 404 — or a 403 on a private repo, which GitHub also reports as 404 to avoid confirming
    /// the repo exists.
    case notFound(String)
    /// The token is valid but wasn't granted a scope this endpoint needs. `needed` comes from
    /// GitHub's `x-accepted-oauth-scopes`, `granted` from `x-oauth-scopes`.
    case insufficientScopes(needed: [String], granted: [String])
    /// Primary or secondary rate limit hit. `resetAt` is when it lifts (from `x-ratelimit-reset` or
    /// `retry-after`), `nil` when GitHub didn't say. The client never sleeps on this — the polling
    /// layer owns the schedule.
    case rateLimited(resetAt: Date?)
    /// A merge GitHub refused (405 "not mergeable", 409 head-sha mismatch / conflict). A UI state,
    /// not a failure: the button disables and explains, it doesn't retry.
    case notMergeable(reason: String)
    /// Any other non-2xx, with GitHub's own JSON `message` (plus its `errors[].message` detail)
    /// extracted — that wording is nearly always the actionable part.
    case http(status: Int, message: String)
    /// The response was 2xx but didn't decode into the expected shape.
    case decoding(String)
    /// The request never completed (offline, TLS, DNS). Carries the underlying error's description
    /// rather than the error itself, so this enum stays `Equatable` for tests and diffing.
    case transport(String)

    public var description: String {
        switch self {
        case .notAuthenticated:
            return "Not signed in to GitHub."
        case .invalidRepoRemote(let remote):
            return "Not a GitHub repository: \(remote)"
        case .unauthorized(let message):
            return message.isEmpty
                ? "GitHub rejected the stored token — sign in again." : message
        case .notFound(let message):
            return message.isEmpty ? "Not found on GitHub." : message
        case .insufficientScopes(let needed, let granted):
            return "The GitHub token is missing a required scope (needs \(needed.joined(separator: ", "))"
                + "; has \(granted.isEmpty ? "none" : granted.joined(separator: ", ")))."
        case .rateLimited(let resetAt):
            guard let resetAt else { return "GitHub rate limit reached." }
            return "GitHub rate limit reached; resets at \(resetAt)."
        case .notMergeable(let reason):
            return reason.isEmpty ? "This pull request can't be merged." : reason
        case .http(let status, let message):
            return message.isEmpty ? "GitHub returned HTTP \(status)" : "\(message) (HTTP \(status))"
        case .decoding(let detail):
            return "GitHub returned an unexpected response: \(detail)"
        case .transport(let detail):
            return "Network error: \(detail)"
        }
    }
}

// MARK: - Rate limit

/// The latest rate-limit headers seen on any response, so the polling layer can slow itself down
/// *before* it gets a 403 rather than after.
public struct GitHubRateLimit: Sendable, Equatable {
    /// `x-ratelimit-limit` — the ceiling for the window (5,000/hour for a user token).
    public let limit: Int?
    /// `x-ratelimit-remaining` — requests left in the window.
    public let remaining: Int?
    /// `x-ratelimit-reset` — when the window rolls over.
    public let resetAt: Date?
    /// When these numbers were read, so a stale snapshot is recognizable as one.
    public let observedAt: Date

    public init(limit: Int?, remaining: Int?, resetAt: Date?, observedAt: Date) {
        self.limit = limit
        self.remaining = remaining
        self.resetAt = resetAt
        self.observedAt = observedAt
    }

    /// True while the current window is spent. Once `resetAt` passes the observation is stale and
    /// must not keep polling suspended forever.
    public func isExhausted(at now: Date) -> Bool {
        (remaining ?? 1) <= 0 && resetAt.map { now < $0 } == true
    }
}

// MARK: - User

public struct GitHubUser: Decodable, Sendable, Equatable, Hashable {
    public let login: String
    public let id: Int?
    /// Display name; `null` for accounts that never set one.
    public let name: String?
    public let avatarURL: String?
    public let htmlURL: String?

    public init(
        login: String, id: Int? = nil, name: String? = nil,
        avatarURL: String? = nil, htmlURL: String? = nil
    ) {
        self.login = login
        self.id = id
        self.name = name
        self.avatarURL = avatarURL
        self.htmlURL = htmlURL
    }

    enum CodingKeys: String, CodingKey {
        case login, id, name
        case avatarURL = "avatar_url"
        case htmlURL = "html_url"
    }
}

// MARK: - Repository

/// What the token may do with a repo. Absent entirely for an unauthenticated read, and for some
/// list responses — hence every field optional.
public struct GitHubRepositoryPermissions: Decodable, Sendable, Equatable {
    public let admin: Bool?
    public let maintain: Bool?
    public let push: Bool?
    public let pull: Bool?

    public init(admin: Bool? = nil, maintain: Bool? = nil, push: Bool? = nil, pull: Bool? = nil) {
        self.admin = admin
        self.maintain = maintain
        self.push = push
        self.pull = pull
    }

    /// Whether this token can push (and therefore open a PR from a branch in this repo rather than
    /// needing a fork).
    public var canPush: Bool { push == true || admin == true || maintain == true }
}

public struct GitHubRepository: Decodable, Sendable, Equatable {
    public let id: Int?
    public let name: String
    public let fullName: String
    public let owner: GitHubUser?
    /// `private` in GitHub's JSON — renamed here because `private` is a Swift keyword and the
    /// backticked form reads badly at every call site.
    public let isPrivate: Bool?
    public let defaultBranch: String?
    public let htmlURL: String?
    public let description: String?
    public let permissions: GitHubRepositoryPermissions?
    public let fork: Bool?
    public let archived: Bool?
    public let updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, owner, description, permissions, fork, archived
        case fullName = "full_name"
        case isPrivate = "private"
        case defaultBranch = "default_branch"
        case htmlURL = "html_url"
        case updatedAt = "updated_at"
    }

    /// The identity this repo is addressed by. Prefers the structured `owner` object, falling back
    /// to splitting `full_name` for the few responses that omit it.
    public var repoID: GitHubRepoID? {
        if let owner { return GitHubRepoID(owner: owner.login, name: name) }
        let parts = fullName.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        return GitHubRepoID(owner: parts[0], name: parts[1])
    }
}

/// A git ref inside a branch/PR payload — enough to check out or compare.
public struct GitHubCommitRef: Decodable, Sendable, Equatable {
    public let sha: String
    public let url: String?
}

public struct GitHubBranch: Decodable, Sendable, Equatable {
    public let name: String
    public let commit: GitHubCommitRef?
    public let protected: Bool?
}

// MARK: - Pull requests

/// The `state` filter for a PR listing. `all` is GitHub's own spelling.
public enum GitHubPullRequestListState: String, Sendable, CaseIterable {
    case open, closed, all
}

/// The states a PR can be *set* to. GitHub has no "merged" state — a merged PR is `closed` with
/// `merged: true`.
public enum GitHubPullRequestState: String, Sendable, Codable, CaseIterable {
    case open, closed
}

public enum GitHubMergeMethod: String, Sendable, CaseIterable {
    case merge, squash, rebase
}

/// One side of a PR: the branch, its tip, and (for a fork PR) the repo it lives in.
public struct GitHubPullRequestRef: Decodable, Sendable, Equatable {
    /// The branch name, e.g. `nucleic/feature`.
    public let ref: String
    public let sha: String
    /// `owner:branch` for a cross-repo PR, plain `branch` otherwise.
    public let label: String?
    /// Absent when the source repo has been deleted since the PR was opened.
    public let repo: GitHubRepository?
}

public struct GitHubPullRequest: Decodable, Sendable, Equatable {
    public let number: Int
    public let id: Int?
    /// GraphQL's global node id, needed for mutations REST does not expose (such as draft toggles).
    public let nodeID: String?
    public let title: String
    public let body: String?
    /// `open` or `closed`. Kept as a raw string so an unforeseen value can't fail the decode;
    /// ``pullState`` gives the typed reading.
    public let state: String
    public let draft: Bool?
    public let merged: Bool?
    /// GitHub computes mergeability asynchronously: `null` means "ask again in a moment", not
    /// "unmergeable". Only present on the single-PR endpoint, never in a list.
    public let mergeable: Bool?
    /// `clean`, `dirty`, `blocked`, `behind`, `unstable`, `draft`, `unknown`.
    public let mergeableState: String?
    public let htmlURL: String?
    public let head: GitHubPullRequestRef
    public let base: GitHubPullRequestRef
    public let user: GitHubUser?
    /// Individual reviewers GitHub has explicitly requested on this PR. Present in the pull-list
    /// response, so sidebar attention can use the actual assignment without a per-PR request.
    public let requestedReviewers: [GitHubUser]?
    /// The accounts GitHub has assigned this PR to — a separate signal from `requestedReviewers`:
    /// a review request asks you to *judge* the change, an assignment says the change is *yours*.
    /// Also present in the pull-list response, so reading it costs no extra request.
    public let assignees: [GitHubUser]?
    public let additions: Int?
    public let deletions: Int?
    public let changedFiles: Int?
    public let createdAt: Date?
    public let updatedAt: Date?
    public let mergedAt: Date?
    public let mergeCommitSHA: String?

    enum CodingKeys: String, CodingKey {
        case number, id, title, body, state, draft, merged, mergeable, head, base, user, assignees
        case requestedReviewers = "requested_reviewers"
        case additions, deletions
        case nodeID = "node_id"
        case mergeableState = "mergeable_state"
        case htmlURL = "html_url"
        case changedFiles = "changed_files"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case mergedAt = "merged_at"
        case mergeCommitSHA = "merge_commit_sha"
    }

    /// The typed `state`, or `nil` for a value GitHub hasn't documented.
    public var pullState: GitHubPullRequestState? { GitHubPullRequestState(rawValue: state) }
    public var isOpen: Bool { state == GitHubPullRequestState.open.rawValue }
}

public struct GitHubPullRequestFile: Decodable, Sendable, Equatable {
    public let filename: String
    public let status: String
    public let additions: Int
    public let deletions: Int
    public let changes: Int
    public let patch: String?
    public let previousFilename: String?
    public let sha: String?
    public let blobURL: String?

    enum CodingKeys: String, CodingKey {
        case filename, status, additions, deletions, changes, patch, sha
        case previousFilename = "previous_filename"
        case blobURL = "blob_url"
    }
}

public struct GitHubPullRequestCommit: Decodable, Sendable, Equatable {
    public let sha: String
    public let message: String
    public let authorName: String?
    public let authorDate: Date?
    public let authorLogin: String?
    public let htmlURL: String?

    enum CodingKeys: String, CodingKey {
        case sha, commit, author
        case htmlURL = "html_url"
    }

    private struct Commit: Decodable {
        let message: String
        let author: CommitAuthor?

        enum CodingKeys: String, CodingKey {
            case message, author
        }
    }

    private struct CommitAuthor: Decodable {
        let name: String?
        let date: Date?

        enum CodingKeys: String, CodingKey {
            case name, date
        }
    }

    private struct Login: Decodable {
        let login: String?

        enum CodingKeys: String, CodingKey {
            case login
        }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sha = try values.decode(String.self, forKey: .sha)
        let detail = try values.decode(Commit.self, forKey: .commit)
        message = detail.message
        authorName = detail.author?.name
        authorDate = detail.author?.date
        authorLogin = try values.decodeIfPresent(Login.self, forKey: .author)?.login
        htmlURL = try values.decodeIfPresent(String.self, forKey: .htmlURL)
    }
}

public struct GitHubIssueComment: Decodable, Sendable, Equatable {
    public let id: Int64
    public let body: String
    public let user: GitHubUser?
    public let createdAt: Date
    public let updatedAt: Date?
    public let htmlURL: String?

    enum CodingKeys: String, CodingKey {
        case id, body, user
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case htmlURL = "html_url"
    }
}

public struct GitHubReviewComment: Decodable, Sendable, Equatable {
    public let id: Int64
    public let body: String
    public let path: String
    public let line: Int?
    public let originalLine: Int?
    public let diffHunk: String?
    public let user: GitHubUser?
    public let createdAt: Date
    public let inReplyToID: Int64?
    public let htmlURL: String?

    enum CodingKeys: String, CodingKey {
        case id, body, path, line, user
        case originalLine = "original_line"
        case diffHunk = "diff_hunk"
        case createdAt = "created_at"
        case inReplyToID = "in_reply_to_id"
        case htmlURL = "html_url"
    }
}

/// Which side of a split pull-request diff a review comment addresses.
public enum GitHubReviewCommentSide: String, Codable, Sendable, Equatable {
    case left = "LEFT"
    case right = "RIGHT"
}

/// The payload for posting one immediately-visible inline review comment.
///
/// `line` is the last line in the range. A single-line comment leaves `startLine` and
/// `startSide` nil; a multi-line comment supplies both.
public struct GitHubReviewCommentCreation: Sendable, Equatable {
    public let body: String
    public let commitID: String
    public let path: String
    public let line: Int
    public let side: GitHubReviewCommentSide
    public let startLine: Int?
    public let startSide: GitHubReviewCommentSide?

    public init(
        body: String,
        commitID: String,
        path: String,
        line: Int,
        side: GitHubReviewCommentSide,
        startLine: Int? = nil,
        startSide: GitHubReviewCommentSide? = nil
    ) {
        self.body = body
        self.commitID = commitID
        self.path = path
        self.line = line
        self.side = side
        self.startLine = startLine
        self.startSide = startSide
    }
}

/// One locally-drafted inline comment submitted as part of a single review.
///
/// New callers should use the line/side initializer. The position initializer remains available
/// because GitHub's review endpoint still accepts legacy diff positions and existing drafts may
/// have been captured that way.
public struct GitHubReviewCommentInput: Sendable, Equatable {
    public let body: String
    public let path: String
    public let line: Int?
    public let side: GitHubReviewCommentSide?
    public let startLine: Int?
    public let startSide: GitHubReviewCommentSide?
    public let position: Int?

    public init(
        body: String,
        path: String,
        line: Int,
        side: GitHubReviewCommentSide,
        startLine: Int? = nil,
        startSide: GitHubReviewCommentSide? = nil
    ) {
        self.body = body
        self.path = path
        self.line = line
        self.side = side
        self.startLine = startLine
        self.startSide = startSide
        self.position = nil
    }

    public init(body: String, path: String, position: Int) {
        self.body = body
        self.path = path
        self.line = nil
        self.side = nil
        self.startLine = nil
        self.startSide = nil
        self.position = position
    }
}

/// The GraphQL identity pair for a comment inside a review thread. The REST comment list uses
/// `databaseID`; `nodeID` is what GraphQL mutations address.
public struct GitHubReviewThreadComment: Decodable, Sendable, Equatable, Identifiable {
    public let nodeID: String
    public let databaseID: Int64?

    public var id: String { nodeID }

    enum CodingKeys: String, CodingKey {
        case nodeID = "id"
        case databaseID = "databaseId"
    }
}

/// One pull-request review conversation with its server-side resolution state.
///
/// Full bodies/authors live in ``GitHubReviewComment``. Join those REST models to `comments` by
/// `GitHubReviewComment.id == GitHubReviewThreadComment.databaseID`.
public struct GitHubReviewThread: Decodable, Sendable, Equatable, Identifiable {
    public let nodeID: String
    public let isResolved: Bool
    public let isOutdated: Bool
    public let path: String
    public let line: Int?
    public let comments: [GitHubReviewThreadComment]

    public var id: String { nodeID }

    enum CodingKeys: String, CodingKey {
        case nodeID = "id"
        case isResolved, isOutdated, path, line, comments
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        nodeID = try values.decode(String.self, forKey: .nodeID)
        isResolved = try values.decode(Bool.self, forKey: .isResolved)
        isOutdated = try values.decode(Bool.self, forKey: .isOutdated)
        path = try values.decode(String.self, forKey: .path)
        line = try values.decodeIfPresent(Int.self, forKey: .line)
        let connection = try values.decode(CommentConnection.self, forKey: .comments)
        comments = connection.nodes.compactMap { $0 }
    }

    private struct CommentConnection: Decodable {
        let nodes: [GitHubReviewThreadComment?]
    }
}

/// The thread state returned from `resolveReviewThread` / `unresolveReviewThread`.
public struct GitHubReviewThreadResolution: Decodable, Sendable, Equatable {
    public let nodeID: String
    public let isResolved: Bool

    enum CodingKeys: String, CodingKey {
        case nodeID = "id"
        case isResolved
    }
}

public struct GitHubRequestedReviewers: Decodable, Sendable, Equatable {
    public let users: [GitHubUser]
    public let teams: [GitHubTeam]

    enum CodingKeys: String, CodingKey {
        case users, teams
    }
}

public struct GitHubTeam: Decodable, Sendable, Equatable {
    public let name: String
    public let slug: String

    enum CodingKeys: String, CodingKey {
        case name, slug
    }
}

/// The result of `PUT /pulls/{n}/merge`. A refused merge throws ``GitHubAPIError/notMergeable(reason:)``
/// rather than arriving here with `merged: false`.
public struct GitHubMergeResult: Decodable, Sendable, Equatable {
    public let sha: String?
    public let merged: Bool?
    public let message: String?
}

// MARK: - Reviews

public enum GitHubReviewEvent: String, Sendable {
    case approve = "APPROVE"
    case requestChanges = "REQUEST_CHANGES"
    case comment = "COMMENT"
}

public struct GitHubReview: Decodable, Sendable, Equatable {
    public let id: Int
    public let user: GitHubUser?
    /// `APPROVED`, `CHANGES_REQUESTED`, `COMMENTED`, `DISMISSED`, or `PENDING`.
    public let state: String
    public let body: String?
    public let submittedAt: Date?
    public let htmlURL: String?

    enum CodingKeys: String, CodingKey {
        case id, user, state, body
        case submittedAt = "submitted_at"
        case htmlURL = "html_url"
    }
}

/// Reviews reduced to the three numbers a PR row shows.
///
/// GitHub returns *every* review event, so a reviewer who requested changes and then approved
/// appears twice; counting raw states would show both a block and an approval for one person.
/// ``from(reviews:)`` keeps only each user's latest verdict, which is what GitHub's own UI (and
/// branch protection) counts.
public struct GitHubReviewSummary: Sendable, Equatable {
    public let approved: Int
    public let changesRequested: Int
    public let commented: Int

    public init(approved: Int, changesRequested: Int, commented: Int) {
        self.approved = approved
        self.changesRequested = changesRequested
        self.commented = commented
    }

    public static let empty = GitHubReviewSummary(approved: 0, changesRequested: 0, commented: 0)

    /// True when someone is blocking the merge.
    public var isBlocked: Bool { changesRequested > 0 }

    /// Reduce a review list to latest-verdict-per-user counts.
    ///
    /// `PENDING` (an unsubmitted draft review, visible only to its author) and `DISMISSED` (a
    /// verdict explicitly retracted) are dropped before the reduction — neither is a live verdict,
    /// and letting a dismissal count as "the latest" would erase the earlier approval it replaced
    /// without adding anything. Ordering is by `submitted_at`, with the review `id` as a tiebreak
    /// so two reviews sharing a timestamp still reduce deterministically. A review with no `user`
    /// (a deleted account) is counted individually rather than collapsed with the other nameless
    /// ones.
    public static func from(reviews: [GitHubReview]) -> GitHubReviewSummary {
        let live = reviews.filter { review in
            let state = review.state.uppercased()
            return state == "APPROVED" || state == "CHANGES_REQUESTED" || state == "COMMENTED"
        }
        let ordered = live.sorted { lhs, rhs in
            let l = lhs.submittedAt ?? .distantPast
            let r = rhs.submittedAt ?? .distantPast
            return l == r ? lhs.id < rhs.id : l < r
        }
        var latest: [String: String] = [:]
        for review in ordered {
            let key = review.user?.login ?? "\u{1}anonymous-\(review.id)"
            latest[key] = review.state.uppercased()
        }
        var approved = 0, changesRequested = 0, commented = 0
        for state in latest.values {
            switch state {
            case "APPROVED": approved += 1
            case "CHANGES_REQUESTED": changesRequested += 1
            default: commented += 1
            }
        }
        return GitHubReviewSummary(
            approved: approved, changesRequested: changesRequested, commented: commented)
    }
}

// MARK: - Checks

/// A legacy commit-status context (`GET /commits/{ref}/status`) — what Travis-era integrations and
/// many bots still report through.
public struct GitHubStatusContext: Decodable, Sendable, Equatable {
    /// `pending`, `success`, `failure`, or `error`.
    public let state: String
    public let context: String
    public let description: String?
    public let targetURL: String?
    public let updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case state, context, description
        case targetURL = "target_url"
        case updatedAt = "updated_at"
    }
}

public struct GitHubCombinedStatus: Decodable, Sendable, Equatable {
    public let state: String
    public let statuses: [GitHubStatusContext]
    public let totalCount: Int?
    public let sha: String?

    enum CodingKeys: String, CodingKey {
        case state, statuses, sha
        case totalCount = "total_count"
    }
}

/// A GitHub Actions (or Checks API) run against a commit.
public struct GitHubCheckRun: Decodable, Sendable, Equatable {
    public let id: Int
    public let name: String
    /// `queued`, `in_progress`, `completed`, or (newer) `waiting`/`requested`/`pending`.
    public let status: String
    /// `success`, `failure`, `neutral`, `cancelled`, `timed_out`, `action_required`, `skipped` —
    /// `null` until `status` is `completed`.
    public let conclusion: String?
    public let detailsURL: String?
    public let startedAt: Date?
    public let completedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, status, conclusion
        case detailsURL = "details_url"
        case startedAt = "started_at"
        case completedAt = "completed_at"
    }
}

public struct GitHubCheckRunList: Decodable, Sendable, Equatable {
    public let totalCount: Int?
    public let checkRuns: [GitHubCheckRun]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case checkRuns = "check_runs"
    }
}

/// CI verdict for a commit, rolled up from both of GitHub's check surfaces.
public enum GitHubCheckState: String, Sendable, Equatable, CaseIterable {
    /// Nothing reported against this commit — no CI, not "not yet". A distinct state because a UI
    /// that renders it as "pending" leaves a spinner up forever on a repo without workflows.
    case none
    case pending
    case failing
    case passing
}

/// One row in a checks display, normalized across commit statuses and check runs.
public struct GitHubCheckEntry: Sendable, Equatable {
    public let name: String
    /// `queued`, `in_progress`, `completed`, `pending` — check-run vocabulary, with a status
    /// context's `pending` mapped straight through.
    public let status: String
    /// `success`, `failure`, `error`, `neutral`, `skipped`, `cancelled`, `timed_out`,
    /// `action_required` — `nil` while still running.
    public let conclusion: String?
    public let detailsURL: String?

    public init(name: String, status: String, conclusion: String?, detailsURL: String?) {
        self.name = name
        self.status = status
        self.conclusion = conclusion
        self.detailsURL = detailsURL
    }

    /// True once this entry has a verdict.
    public var isComplete: Bool { status == "completed" || conclusion != nil }
}

/// The combined CI picture for a ref: an overall verdict plus the individual entries behind it.
public struct GitHubCheckSummary: Sendable, Equatable {
    public let state: GitHubCheckState
    public let entries: [GitHubCheckEntry]

    public init(state: GitHubCheckState, entries: [GitHubCheckEntry]) {
        self.state = state
        self.entries = entries
    }

    public static let none = GitHubCheckSummary(state: .none, entries: [])

    public var passing: Bool { state == .passing }

    /// The conclusions that count as a failure. `cancelled` and `timed_out` are included: a run
    /// that didn't finish isn't a pass, and showing it green would be the worst kind of wrong.
    /// `neutral` and `skipped` are not — GitHub's own merge gating treats them as satisfied.
    public static let failingConclusions: Set<String> = [
        "failure", "error", "timed_out", "action_required", "cancelled", "stale",
    ]

    /// Roll a commit's legacy statuses and its check runs into one verdict.
    ///
    /// Precedence follows GitHub's own: **pending beats failing beats passing** — while anything is
    /// still running the answer is "not yet", even if another job already failed, because the final
    /// picture isn't in. Both surfaces empty → ``GitHubCheckState/none``.
    public static func from(
        status: GitHubCombinedStatus?, checkRuns: [GitHubCheckRun]
    ) -> GitHubCheckSummary {
        var entries: [GitHubCheckEntry] = []

        for context in status?.statuses ?? [] {
            // A status context has no status/conclusion split: `pending` is in-flight, everything
            // else is its own verdict.
            let isPending = context.state.lowercased() == "pending"
            entries.append(
                GitHubCheckEntry(
                    name: context.context,
                    status: isPending ? "pending" : "completed",
                    conclusion: isPending ? nil : context.state.lowercased(),
                    detailsURL: context.targetURL))
        }
        for run in checkRuns {
            entries.append(
                GitHubCheckEntry(
                    name: run.name,
                    status: run.status.lowercased(),
                    conclusion: run.conclusion?.lowercased(),
                    detailsURL: run.detailsURL))
        }

        guard !entries.isEmpty else { return .none }
        if entries.contains(where: { !$0.isComplete }) {
            return GitHubCheckSummary(state: .pending, entries: entries)
        }
        if entries.contains(where: { failingConclusions.contains($0.conclusion ?? "") }) {
            return GitHubCheckSummary(state: .failing, entries: entries)
        }
        return GitHubCheckSummary(state: .passing, entries: entries)
    }
}

// MARK: - Actions

public struct GitHubWorkflow: Decodable, Sendable, Equatable {
    public let id: Int
    public let name: String
    /// `.github/workflows/ci.yml` — also accepted in place of the numeric id when dispatching.
    public let path: String
    /// `active`, `disabled_manually`, `disabled_inactivity`.
    public let state: String?
    public let htmlURL: String?
    public let badgeURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name, path, state
        case htmlURL = "html_url"
        case badgeURL = "badge_url"
    }

    /// The file name a UI shows when `name` is absent or unhelpful.
    public var fileName: String { (path as NSString).lastPathComponent }
}

public struct GitHubWorkflowList: Decodable, Sendable, Equatable {
    public let totalCount: Int?
    public let workflows: [GitHubWorkflow]

    enum CodingKeys: String, CodingKey {
        case workflows
        case totalCount = "total_count"
    }
}

public struct GitHubWorkflowRun: Decodable, Sendable, Equatable {
    public let id: Int
    public let name: String?
    public let headBranch: String?
    public let headSHA: String?
    /// `queued`, `in_progress`, `completed`, `waiting`, `requested`, `pending`.
    public let status: String?
    /// `success`, `failure`, `cancelled`, `skipped`, `timed_out`, `action_required`, `neutral` —
    /// `nil` until completed.
    public let conclusion: String?
    public let htmlURL: String?
    public let runNumber: Int?
    public let event: String?
    public let workflowID: Int?
    public let createdAt: Date?
    public let updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, status, conclusion, event
        case headBranch = "head_branch"
        case headSHA = "head_sha"
        case htmlURL = "html_url"
        case runNumber = "run_number"
        case workflowID = "workflow_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public var isFinished: Bool { status == "completed" }
}

public struct GitHubWorkflowRunList: Decodable, Sendable, Equatable {
    public let totalCount: Int?
    public let workflowRuns: [GitHubWorkflowRun]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case workflowRuns = "workflow_runs"
    }
}

public struct GitHubWorkflowJob: Decodable, Sendable, Equatable {
    public let id: Int
    public let runID: Int?
    public let name: String
    public let status: String
    public let conclusion: String?
    public let startedAt: Date?
    public let completedAt: Date?
    public let htmlURL: String?
    public let steps: [GitHubWorkflowStep]

    enum CodingKeys: String, CodingKey {
        case id, name, status, conclusion, steps
        case runID = "run_id"
        case startedAt = "started_at"
        case completedAt = "completed_at"
        case htmlURL = "html_url"
    }
}

public struct GitHubWorkflowStep: Decodable, Sendable, Equatable {
    public let name: String
    public let status: String
    public let conclusion: String?
    public let number: Int
    public let startedAt: Date?
    public let completedAt: Date?

    enum CodingKeys: String, CodingKey {
        case name, status, conclusion, number
        case startedAt = "started_at"
        case completedAt = "completed_at"
    }
}

public struct GitHubWorkflowJobList: Decodable, Sendable, Equatable {
    public let totalCount: Int?
    public let jobs: [GitHubWorkflowJob]

    enum CodingKeys: String, CodingKey {
        case jobs
        case totalCount = "total_count"
    }
}

public struct GitHubArtifact: Decodable, Sendable, Equatable {
    public let id: Int
    public let name: String
    public let sizeInBytes: Int
    public let expired: Bool
    public let createdAt: Date?
    public let archiveDownloadURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name, expired
        case sizeInBytes = "size_in_bytes"
        case createdAt = "created_at"
        case archiveDownloadURL = "archive_download_url"
    }
}

public struct GitHubArtifactList: Decodable, Sendable, Equatable {
    public let totalCount: Int?
    public let artifacts: [GitHubArtifact]

    enum CodingKeys: String, CodingKey {
        case artifacts
        case totalCount = "total_count"
    }
}

// MARK: - Releases and packages

public struct GitHubRelease: Decodable, Sendable, Equatable {
    public let id: Int
    public let tagName: String
    public let name: String?
    public let body: String?
    public let draft: Bool
    public let prerelease: Bool
    public let createdAt: Date?
    public let publishedAt: Date?
    public let htmlURL: String?
    public let authorLogin: String?

    enum CodingKeys: String, CodingKey {
        case id, name, body, draft, prerelease, author
        case tagName = "tag_name"
        case createdAt = "created_at"
        case publishedAt = "published_at"
        case htmlURL = "html_url"
    }

    private struct Author: Decodable {
        let login: String?

        enum CodingKeys: String, CodingKey {
            case login
        }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        tagName = try values.decode(String.self, forKey: .tagName)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        body = try values.decodeIfPresent(String.self, forKey: .body)
        draft = try values.decode(Bool.self, forKey: .draft)
        prerelease = try values.decode(Bool.self, forKey: .prerelease)
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt)
        publishedAt = try values.decodeIfPresent(Date.self, forKey: .publishedAt)
        htmlURL = try values.decodeIfPresent(String.self, forKey: .htmlURL)
        authorLogin = try values.decodeIfPresent(Author.self, forKey: .author)?.login
    }
}

public struct GitHubTag: Decodable, Sendable, Equatable {
    public let name: String
    public let commitSHA: String

    enum CodingKeys: String, CodingKey {
        case name, commit
    }

    private struct Commit: Decodable {
        let sha: String

        enum CodingKeys: String, CodingKey {
            case sha
        }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        commitSHA = try values.decode(Commit.self, forKey: .commit).sha
    }
}

public struct GitHubPackage: Decodable, Sendable, Equatable {
    public let id: Int
    public let name: String
    public let packageType: String
    public let versionCount: Int?
    public let visibility: String?
    public let htmlURL: String?
    public let updatedAt: Date?
    public let repositoryFullName: String?

    enum CodingKeys: String, CodingKey {
        case id, name, visibility, repository
        case packageType = "package_type"
        case versionCount = "version_count"
        case htmlURL = "html_url"
        case updatedAt = "updated_at"
    }

    private struct Repository: Decodable {
        let fullName: String?

        enum CodingKeys: String, CodingKey {
            case fullName = "full_name"
        }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        packageType = try values.decode(String.self, forKey: .packageType)
        versionCount = try values.decodeIfPresent(Int.self, forKey: .versionCount)
        visibility = try values.decodeIfPresent(String.self, forKey: .visibility)
        htmlURL = try values.decodeIfPresent(String.self, forKey: .htmlURL)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt)
        repositoryFullName = try values.decodeIfPresent(Repository.self, forKey: .repository)?.fullName
    }
}

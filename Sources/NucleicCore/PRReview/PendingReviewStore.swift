import Foundation
import Observation

public enum PendingReviewSide: String, Codable, Sendable, Equatable, Hashable {
    case left = "LEFT"
    case right = "RIGHT"

    public var githubSide: GitHubReviewCommentSide {
        switch self {
        case .left: .left
        case .right: .right
        }
    }
}

public struct PendingReviewAnchor: Codable, Sendable, Equatable, Hashable {
    public var path: String
    public var line: Int
    public var side: PendingReviewSide
    public var startLine: Int?
    public var startSide: PendingReviewSide?

    public init(
        path: String,
        line: Int,
        side: PendingReviewSide,
        startLine: Int? = nil,
        startSide: PendingReviewSide? = nil
    ) {
        self.path = path
        self.line = line
        self.side = side
        self.startLine = startLine
        self.startSide = startSide
    }

    public var contextLabel: String {
        if let startLine, startLine != line {
            return "\(path):\(startLine)–\(line)"
        }
        return "\(path):\(line)"
    }
}

public struct PendingReviewDraft: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var anchor: PendingReviewAnchor
    public var body: String
    public var createdAt: Date
    public var headSHA: String

    public init(
        id: UUID = UUID(),
        anchor: PendingReviewAnchor,
        body: String,
        createdAt: Date = Date(),
        headSHA: String
    ) {
        self.id = id
        self.anchor = anchor
        self.body = body
        self.createdAt = createdAt
        self.headSHA = headSHA
    }

    public var githubInput: GitHubReviewCommentInput {
        GitHubReviewCommentInput(
            body: body,
            path: anchor.path,
            line: anchor.line,
            side: anchor.side.githubSide,
            startLine: anchor.startLine,
            startSide: anchor.startSide?.githubSide)
    }
}

public struct PendingReviewKey: Codable, Sendable, Equatable, Hashable {
    public let root: String
    public let number: Int

    public init(root: String, number: Int) {
        self.root = root
        self.number = number
    }
}

/// Durable local review state. One JSON envelope holds independently-keyed PR buckets so opening
/// another repository or pull request can never displace work that has not been submitted yet.
///
/// Lives in NucleicCore rather than beside the pull-request views because it is no longer only the
/// user who writes to it: a chat opened for a pull request seeds drafts here through the
/// `nucleic_pull_request_review` tool, and that handler is built in `AppStore`.
@MainActor
@Observable
public final class PendingReviewStore {
    public static let shared = PendingReviewStore()

    public private(set) var draftsByReview: [PendingReviewKey: [PendingReviewDraft]] = [:]
    public private(set) var persistenceError: String?

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let fileManager: FileManager

    public init(
        fileURL: URL = NucleicPaths.dataRoot.appendingPathComponent("pending-reviews.json"),
        clock: @escaping () -> Date = Date.init,
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.clock = clock
        self.fileManager = fileManager
        load()
    }

    public func drafts(root: String, number: Int) -> [PendingReviewDraft] {
        draftsByReview[PendingReviewKey(root: root, number: number)] ?? []
    }

    public func count(root: String, number: Int) -> Int {
        drafts(root: root, number: number).count
    }

    public func isStale(root: String, number: Int, currentHeadSHA: String) -> Bool {
        drafts(root: root, number: number).contains { $0.headSHA != currentHeadSHA }
    }

    @discardableResult
    public func add(
        root: String,
        number: Int,
        anchor: PendingReviewAnchor,
        body: String,
        headSHA: String
    ) -> PendingReviewDraft? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let key = PendingReviewKey(root: root, number: number)
        let draft = PendingReviewDraft(
            anchor: anchor, body: trimmed, createdAt: clock(), headSHA: headSHA)
        let previous = draftsByReview[key]
        draftsByReview[key, default: []].append(draft)
        guard persist() else {
            if let previous { draftsByReview[key] = previous }
            else { draftsByReview.removeValue(forKey: key) }
            return nil
        }
        return draft
    }

    @discardableResult
    public func update(
        root: String,
        number: Int,
        id: UUID,
        body: String,
        anchor: PendingReviewAnchor? = nil
    ) -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = PendingReviewKey(root: root, number: number)
        guard !trimmed.isEmpty,
              let index = draftsByReview[key]?.firstIndex(where: { $0.id == id })
        else { return false }
        let previous = draftsByReview[key]
        draftsByReview[key]?[index].body = trimmed
        if let anchor { draftsByReview[key]?[index].anchor = anchor }
        guard persist() else {
            draftsByReview[key] = previous
            return false
        }
        return true
    }

    public func delete(root: String, number: Int, id: UUID) {
        let key = PendingReviewKey(root: root, number: number)
        guard var drafts = draftsByReview[key] else { return }
        let previous = drafts
        drafts.removeAll { $0.id == id }
        if drafts.isEmpty { draftsByReview.removeValue(forKey: key) }
        else { draftsByReview[key] = drafts }
        if !persist() { draftsByReview[key] = previous }
    }

    public func clear(root: String, number: Int) {
        let key = PendingReviewKey(root: root, number: number)
        guard let previous = draftsByReview.removeValue(forKey: key) else { return }
        if !persist() { draftsByReview[key] = previous }
    }

    /// The mutation caller reports success only after GitHub accepted the batched review. Keeping
    /// this edge in the store makes it difficult for a failed submission to accidentally erase
    /// the user's drafts.
    public func completeSubmission(root: String, number: Int, succeeded: Bool) {
        guard succeeded else { return }
        clear(root: root, number: number)
    }

    /// Seed the anchorable findings of an agent-filed review as drafts, and report what happened in
    /// one line the agent can read back.
    ///
    /// Everything about this is deliberately additive: a finding the user has already been shown
    /// (same file, line and body) is skipped rather than duplicated, so re-running a review inside
    /// the same chat converges instead of piling up, and nothing here talks to GitHub — the drafts
    /// wait in the pull-request viewer for the user to submit.
    ///
    /// `headSHA` is the commit the review was taken against; with no head to pin them to, drafts
    /// would be unanchorable and ``isStale`` could not reason about them, so this seeds nothing and
    /// says so.
    @discardableResult
    public func seed(
        review: PullRequestReview, root: String, number: Int, headSHA: String?
    ) -> String {
        let findingCount = review.findings.count
        let recorded = findingCount == 1 ? "1 finding" : "\(findingCount) findings"
        guard let headSHA, !headSHA.isEmpty else {
            return "Recorded \(recorded) on #\(number). No draft comments were created: this chat "
                + "doesn't know which commit the pull request's head is at, so there is nothing to "
                + "pin them to. The findings are shown in the transcript."
        }

        var existing = Set(
            drafts(root: root, number: number).map { Self.dedupeKey($0.anchor, $0.body) })
        var seeded = 0
        for finding in review.findings {
            guard let anchor = finding.anchor else { continue }
            let body = finding.commentBody
            let pending = PendingReviewAnchor(path: anchor.path, line: anchor.line, side: .right)
            let key = Self.dedupeKey(pending, body.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !existing.contains(key) else { continue }
            guard add(root: root, number: number, anchor: pending, body: body, headSHA: headSHA)
                != nil
            else { continue }
            existing.insert(key)
            seeded += 1
        }

        if seeded == 0 {
            return "Recorded \(recorded) on #\(number). None became draft comments — a finding "
                + "needs a `file` and a 1-based `line` to be pinned to the diff (or these were "
                + "already drafted). The findings are shown in the transcript."
        }
        let drafted = seeded == 1 ? "1 draft comment" : "\(seeded) draft comments"
        return "Recorded \(recorded) on #\(number); \(drafted) now waiting in the pull-request "
            + "viewer for the user to submit. Nothing was sent to GitHub."
    }

    private static func dedupeKey(_ anchor: PendingReviewAnchor, _ body: String) -> String {
        "\(anchor.path)|\(anchor.line)|\(anchor.side.rawValue)|\(body)"
    }

    private struct Envelope: Codable {
        var version = 1
        var buckets: [Bucket]
    }

    private struct Bucket: Codable {
        var key: PendingReviewKey
        var drafts: [PendingReviewDraft]
    }

    private func load() {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            draftsByReview = Dictionary(
                envelope.buckets.map { ($0.key, $0.drafts) },
                uniquingKeysWith: { _, newest in newest })
            persistenceError = nil
        } catch {
            persistenceError = "Couldn’t read pending reviews: \(error.localizedDescription)"
        }
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var buckets: [Bucket] = draftsByReview.map { entry in
                Bucket(key: entry.key, drafts: entry.value)
            }
            buckets.sort { lhs, rhs in
                lhs.key.root == rhs.key.root
                    ? lhs.key.number < rhs.key.number
                    : lhs.key.root < rhs.key.root
            }
            let data = try JSONEncoder().encode(Envelope(buckets: buckets))
            try data.write(to: fileURL, options: .atomic)
            persistenceError = nil
            return true
        } catch {
            persistenceError = "Couldn’t save pending reviews: \(error.localizedDescription)"
            return false
        }
    }
}

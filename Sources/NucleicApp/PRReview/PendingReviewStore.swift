import Foundation
import NucleicCore
import Observation

enum PendingReviewSide: String, Codable, Sendable, Equatable, Hashable {
    case left = "LEFT"
    case right = "RIGHT"

    var githubSide: GitHubReviewCommentSide {
        switch self {
        case .left: .left
        case .right: .right
        }
    }
}

struct PendingReviewAnchor: Codable, Sendable, Equatable, Hashable {
    var path: String
    var line: Int
    var side: PendingReviewSide
    var startLine: Int?
    var startSide: PendingReviewSide?

    var contextLabel: String {
        if let startLine, startLine != line {
            return "\(path):\(startLine)–\(line)"
        }
        return "\(path):\(line)"
    }
}

struct PendingReviewDraft: Identifiable, Codable, Sendable, Equatable {
    var id: UUID
    var anchor: PendingReviewAnchor
    var body: String
    var createdAt: Date
    var headSHA: String

    init(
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

    var githubInput: GitHubReviewCommentInput {
        GitHubReviewCommentInput(
            body: body,
            path: anchor.path,
            line: anchor.line,
            side: anchor.side.githubSide,
            startLine: anchor.startLine,
            startSide: anchor.startSide?.githubSide)
    }
}

struct PendingReviewKey: Codable, Sendable, Equatable, Hashable {
    let root: String
    let number: Int
}

/// Durable local review state. One JSON envelope holds independently-keyed PR buckets so opening
/// another repository or pull request can never displace work that has not been submitted yet.
@MainActor
@Observable
final class PendingReviewStore {
    static let shared = PendingReviewStore()

    private(set) var draftsByReview: [PendingReviewKey: [PendingReviewDraft]] = [:]
    private(set) var persistenceError: String?

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let fileManager: FileManager

    init(
        fileURL: URL = NucleicPaths.dataRoot.appendingPathComponent("pending-reviews.json"),
        clock: @escaping () -> Date = Date.init,
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.clock = clock
        self.fileManager = fileManager
        load()
    }

    func drafts(root: String, number: Int) -> [PendingReviewDraft] {
        draftsByReview[PendingReviewKey(root: root, number: number)] ?? []
    }

    func count(root: String, number: Int) -> Int {
        drafts(root: root, number: number).count
    }

    func isStale(root: String, number: Int, currentHeadSHA: String) -> Bool {
        drafts(root: root, number: number).contains { $0.headSHA != currentHeadSHA }
    }

    @discardableResult
    func add(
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
    func update(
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

    func delete(root: String, number: Int, id: UUID) {
        let key = PendingReviewKey(root: root, number: number)
        guard var drafts = draftsByReview[key] else { return }
        let previous = drafts
        drafts.removeAll { $0.id == id }
        if drafts.isEmpty { draftsByReview.removeValue(forKey: key) }
        else { draftsByReview[key] = drafts }
        if !persist() { draftsByReview[key] = previous }
    }

    func clear(root: String, number: Int) {
        let key = PendingReviewKey(root: root, number: number)
        guard let previous = draftsByReview.removeValue(forKey: key) else { return }
        if !persist() { draftsByReview[key] = previous }
    }

    /// The mutation caller reports success only after GitHub accepted the batched review. Keeping
    /// this edge in the store makes it difficult for a failed submission to accidentally erase
    /// the user's drafts.
    func completeSubmission(root: String, number: Int, succeeded: Bool) {
        guard succeeded else { return }
        clear(root: root, number: number)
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

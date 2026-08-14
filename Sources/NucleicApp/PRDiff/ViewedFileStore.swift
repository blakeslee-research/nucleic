import Foundation
import NucleicCore
import Observation

struct ViewedFilesKey: Codable, Sendable, Equatable, Hashable {
    let root: String
    let number: Int
}

/// Which changed files the reviewer has ticked off, per pull request and per head commit.
///
/// "Viewed" is a claim about a *version* of a file, so the head SHA is part of the record rather
/// than something a separate invalidation pass has to chase: when the author pushes, the stored
/// SHA stops matching and every tick disappears, which is the intended behaviour — the review
/// resumes against the code that is actually there now. Reads never mutate (SwiftUI must not have
/// state changing underneath it mid-body), so a stale bucket is merely invisible until the next
/// write or `prune` clears it.
///
/// Storage mirrors `PendingReviewStore`: one JSON envelope of independently-keyed buckets in the
/// app's data root, written atomically, with the in-memory copy rolled back if the write fails.
@MainActor
@Observable
final class ViewedFileStore {
    static let shared = ViewedFileStore()

    private(set) var persistenceError: String?

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let fileManager: FileManager

    private var buckets: [ViewedFilesKey: Bucket] = [:]

    init(
        fileURL: URL = NucleicPaths.dataRoot.appendingPathComponent("pr-viewed-files.json"),
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.fileManager = fileManager
        load()
    }

    func viewedPaths(root: String, number: Int, headSHA: String) -> Set<String> {
        guard let bucket = buckets[ViewedFilesKey(root: root, number: number)],
              bucket.headSHA == headSHA
        else { return [] }
        return bucket.paths
    }

    func count(root: String, number: Int, headSHA: String) -> Int {
        viewedPaths(root: root, number: number, headSHA: headSHA).count
    }

    func isViewed(root: String, number: Int, headSHA: String, path: String) -> Bool {
        viewedPaths(root: root, number: number, headSHA: headSHA).contains(path)
    }

    func setViewed(_ viewed: Bool, root: String, number: Int, headSHA: String, path: String) {
        let key = ViewedFilesKey(root: root, number: number)
        let previous = buckets[key]
        var bucket = previous?.headSHA == headSHA
            ? (previous ?? Bucket(headSHA: headSHA, paths: []))
            : Bucket(headSHA: headSHA, paths: [])
        if viewed { bucket.paths.insert(path) } else { bucket.paths.remove(path) }
        if bucket.paths.isEmpty { buckets.removeValue(forKey: key) } else { buckets[key] = bucket }
        guard !persist() else { return }
        if let previous { buckets[key] = previous } else { buckets.removeValue(forKey: key) }
    }

    /// Drops ticks for files this pull request no longer contains, and anything left behind by an
    /// earlier head commit. Called when the diff is (re)parsed, never during a view update.
    func prune(root: String, number: Int, headSHA: String, keeping paths: Set<String>) {
        let key = ViewedFilesKey(root: root, number: number)
        guard let previous = buckets[key] else { return }
        var updated = previous
        if previous.headSHA != headSHA {
            updated.headSHA = headSHA
            updated.paths = []
        }
        updated.paths.formIntersection(paths)
        guard updated != previous else { return }
        if updated.paths.isEmpty { buckets.removeValue(forKey: key) } else { buckets[key] = updated }
        if !persist() { buckets[key] = previous }
    }

    private struct Bucket: Equatable {
        var headSHA: String
        var paths: Set<String>
    }

    private struct Envelope: Codable {
        var version = 1
        var entries: [Entry]
    }

    private struct Entry: Codable {
        var key: ViewedFilesKey
        var headSHA: String
        var paths: [String]
    }

    private func load() {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let envelope = try JSONDecoder().decode(Envelope.self, from: data)
            buckets = Dictionary(
                envelope.entries.map { ($0.key, Bucket(headSHA: $0.headSHA, paths: Set($0.paths))) },
                uniquingKeysWith: { _, newest in newest })
            persistenceError = nil
        } catch {
            persistenceError = "Couldn’t read viewed files: \(error.localizedDescription)"
        }
    }

    @discardableResult
    private func persist() -> Bool {
        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var entries: [Entry] = buckets.map { entry in
                Entry(
                    key: entry.key,
                    headSHA: entry.value.headSHA,
                    paths: entry.value.paths.sorted())
            }
            entries.sort { lhs, rhs in
                lhs.key.root == rhs.key.root
                    ? lhs.key.number < rhs.key.number
                    : lhs.key.root < rhs.key.root
            }
            let data = try JSONEncoder().encode(Envelope(entries: entries))
            try data.write(to: fileURL, options: .atomic)
            persistenceError = nil
            return true
        } catch {
            persistenceError = "Couldn’t save viewed files: \(error.localizedDescription)"
            return false
        }
    }
}

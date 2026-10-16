import Foundation

/// Pre-images of a lane's paths since its last accepted step checkpoint (B5 §3.6), so promotion
/// can roll the lane back to the cut the backend resumes from, and an aborted adoption can put
/// the tip back.
///
/// The journal is divided into **segments**. Every step fence that arrives opens a new one, and
/// the first touch of a path inside a segment saves what the path held just before it. Accepting
/// a fence drops every segment before the fence's own; rolling back to an accepted fence restores
/// every segment from the fence's onwards, newest first, so the oldest pre-image of each path wins.
/// A fence accepted late (its transcript or native bytes arrived after later ops) is therefore
/// still exact: the ops applied after it sit in its segment or a later one.
///
/// On disk: `<directory>/journal.json` and one blob per saved file. Not thread-safe: one lane
/// replica owns it.
public final class LaneUndoJournal: @unchecked Sendable {
    /// What a path held before a touch: nothing, or the entry and (for a file) its blob.
    public struct Record: Codable, Sendable, Equatable {
        public var segment: UInt64
        public var path: String
        /// Nil: the path did not exist.
        public var entry: LaneEntry?
        /// The blob holding a file's bytes (nil for a symlink, an absent path, or a partial path).
        public var blob: String?
    }

    private struct Index: Codable {
        var segment: UInt64 = 0
        var nextBlob: UInt64 = 0
        var records: [Record] = []
    }

    public let directory: URL
    private var index: Index
    private var touched = Set<String>()

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: directory.appendingPathComponent("journal.json")),
            let saved = try? JSONDecoder().decode(Index.self, from: data)
        {
            index = saved
        } else {
            index = Index()
        }
        touched = Set(index.records.filter { $0.segment == index.segment }.map(\.path))
    }

    /// The segment new touches land in.
    public var segment: UInt64 { index.segment }
    public var records: [Record] { index.records }
    public var isEmpty: Bool { index.records.isEmpty }

    /// Opens a new segment (a fence arrived) and returns it: the fence's own segment.
    @discardableResult
    public func boundary() -> UInt64 {
        index.segment += 1
        touched.removeAll()
        persist()
        return index.segment
    }

    /// Saves what `path` holds under `root` now, unless this segment already saved it.
    public func preserve(_ path: String, entry: LaneEntry?, root: URL) {
        guard !touched.contains(path) else { return }
        touched.insert(path)
        var record = Record(segment: index.segment, path: path, entry: entry)
        if let entry, entry.kind == .file, entry.chunks != nil {
            let source = root.appendingPathComponent(path)
            if let data = FileManager.default.contents(atPath: source.path) {
                index.nextBlob += 1
                let name = "blob-\(index.nextBlob)"
                if (try? data.write(to: directory.appendingPathComponent(name))) != nil {
                    record.blob = name
                }
            }
        }
        index.records.append(record)
        persist()
    }

    /// A fence in `segment` was accepted: every touch before it is history the lane will never
    /// roll back past.
    public func accept(segment: UInt64) {
        let dropped = index.records.filter { $0.segment < segment }
        guard !dropped.isEmpty else { return }
        index.records.removeAll { $0.segment < segment }
        for record in dropped { removeBlob(record.blob) }
        persist()
    }

    /// The records to restore to get back to the state at the start of `segment`: one per path,
    /// the oldest record of each path in or after `segment` (what it held just before the first
    /// touch since then).
    public func restorePlan(to segment: UInt64) -> [Record] {
        var plan: [String: Record] = [:]
        for record in index.records where record.segment >= segment {
            if plan[record.path] == nil { plan[record.path] = record }
        }
        return plan.values.sorted { $0.path < $1.path }
    }

    /// The bytes a record saved.
    public func bytes(of record: Record) -> Data? {
        guard let blob = record.blob else { return nil }
        return FileManager.default.contents(atPath: directory.appendingPathComponent(blob).path)
    }

    /// Forgets everything (the lane was reset into a new tree, or discarded).
    public func clear() {
        for record in index.records { removeBlob(record.blob) }
        index.records.removeAll()
        touched.removeAll()
        persist()
    }

    private func removeBlob(_ name: String?) {
        guard let name else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(index) else { return }
        try? data.write(to: directory.appendingPathComponent("journal.json"), options: .atomic)
    }
}

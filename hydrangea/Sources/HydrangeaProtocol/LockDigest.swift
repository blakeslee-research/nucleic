import Foundation

/// A card's file-lock trail folded into something a person can read at a glance.
///
/// The raw trail is one `NoteLock` per transition per path, and the transcript renders each as
/// its own `Locked · <path>` line. That is fine for an edit card (three lines: waiting →
/// acquired → released, one path) and unreadable for a supervising turn, where a fan-out locks
/// every file its workers touch: hundreds of rows repeating the same eight words, with each path
/// appearing once per transition. The digest fixes both halves of that:
///
/// * **One entry per path**, carrying the state of the *last* event that mentioned it — a
///   lifecycle reads as where the path ended up rather than as three separate rows.
/// * **Grouped by directory** inside each state, so a shared prefix (`Sources/RunnerCore/`) is
///   written once with its basenames beside it instead of retyped down the card.
///
/// Pure data with no UI in it, so the Mac transcript, the phone transcript, and the Workers
/// panel all fold identically (and it's testable off any of them).
public struct LockDigest: Equatable, Sendable {
    /// One path and the state of the last lock event that mentioned it.
    public struct Entry: Equatable, Sendable {
        public let path: String
        public let state: NoteLock.State

        public init(path: String, state: NoteLock.State) {
            self.path = path
            self.state = state
        }
    }

    /// Paths sharing a parent directory, within one state section.
    public struct Directory: Equatable, Sendable {
        /// Repo-relative parent directory, empty for a file at the repo root.
        public let directory: String
        /// Basenames under `directory`, sorted.
        public let files: [String]

        public init(directory: String, files: [String]) {
            self.directory = directory
            self.files = files
        }

        /// The whole group as one path when it holds a single file — a lone file reads better
        /// on one line than as a directory heading with one name under it.
        public var singlePath: String? {
            guard let file = files.first, files.count == 1 else { return nil }
            return directory.isEmpty ? file : "\(directory)/\(file)"
        }
    }

    /// Every path that ended in one state, grouped by directory.
    public struct Section: Equatable, Sendable {
        public let state: NoteLock.State
        public let directories: [Directory]
        /// Paths in this section (not directories) — the section's headline count.
        public let count: Int
    }

    /// One entry per path, in the order the paths were first mentioned.
    public let entries: [Entry]

    /// The states a section can appear in, in the order they're presented: what still blocks the
    /// session first, then what it holds, then what it has given back.
    public static let stateOrder: [NoteLock.State] = [.waiting, .acquired, .released]

    public init(_ locks: [NoteLock]) {
        var latest: [String: NoteLock.State] = [:]
        var order: [String] = []
        for lock in locks {
            for path in lock.paths {
                if latest.updateValue(lock.state, forKey: path) == nil { order.append(path) }
            }
        }
        entries = order.map { Entry(path: $0, state: latest[$0] ?? .acquired) }
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// Distinct paths in the trail — always ≤ the number of raw lock events it folded.
    public var pathCount: Int { entries.count }

    public func count(_ state: NoteLock.State) -> Int {
        entries.reduce(0) { $0 + ($1.state == state ? 1 : 0) }
    }

    /// The state the collapsed line should wear: what the session is still blocked on if
    /// anything, else what it still holds, else the fact that it has released everything.
    public var dominantState: NoteLock.State {
        Self.stateOrder.first { count($0) > 0 } ?? .released
    }

    /// The one-line summary a collapsed lock section shows, e.g. `38 files held · 12 released`.
    /// Only the leading part carries the noun; the rest are bare counts so the line stays short.
    public var headline: String {
        let parts = Self.stateOrder.compactMap { state -> (count: Int, verb: String)? in
            let n = count(state)
            return n > 0 ? (n, Self.verb(state)) : nil
        }
        guard let first = parts.first else { return "No file locks" }
        let head = "\(first.count) \(first.count == 1 ? "file" : "files") \(first.verb)"
        return ([head] + parts.dropFirst().map { "\($0.count) \($0.verb)" }).joined(separator: " · ")
    }

    /// The digest's paths grouped by state and then by directory — built on demand, since only
    /// an *expanded* section renders it (a collapsed one needs the counts alone).
    public var sections: [Section] {
        Self.stateOrder.compactMap { state in
            var byDirectory: [String: [String]] = [:]
            var count = 0
            for entry in entries where entry.state == state {
                let (directory, file) = Self.split(entry.path)
                byDirectory[directory, default: []].append(file)
                count += 1
            }
            guard count > 0 else { return nil }
            let directories = byDirectory.keys.sorted().map {
                Directory(directory: $0, files: byDirectory[$0]?.sorted() ?? [])
            }
            return Section(state: state, directories: directories, count: count)
        }
    }

    /// The past-participle a count reads with: "3 files **held**".
    public static func verb(_ state: NoteLock.State) -> String {
        switch state {
        case .waiting: "waiting"
        case .acquired: "held"
        case .released: "released"
        }
    }

    /// The heading a state's section wears when more than one state is present.
    public static func sectionTitle(_ state: NoteLock.State) -> String {
        switch state {
        case .waiting: "Waiting"
        case .acquired: "Held"
        case .released: "Released"
        }
    }

    /// Collapses each uninterrupted run of same-state lock events into one, so locks taken in
    /// series read as a single `Locked · a, b +N more` line instead of a line per event. A change
    /// of state ends the run (waiting → acquired → released stays three lines); paths keep
    /// first-seen order and appear once.
    public static func mergingRuns(_ locks: [NoteLock]) -> [NoteLock] {
        var merged: [NoteLock] = []
        for lock in locks {
            guard let last = merged.last, last.state == lock.state else {
                merged.append(lock)
                continue
            }
            let seen = Set(last.paths)
            let added = lock.paths.filter { !seen.contains($0) }
            merged[merged.count - 1] = NoteLock(state: last.state, paths: last.paths + added)
        }
        return merged
    }

    /// Splits a repo-relative path into its parent directory (empty at the root) and basename.
    static func split(_ path: String) -> (directory: String, file: String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[path.startIndex..<slash]), String(path[path.index(after: slash)...]))
    }
}

// Extraction shim: replaces Sources/NucleicCore/Conflict.swift for the standalone package.
import Foundation

enum ConflictDetector {
    /// Trim `./`, surrounding slashes, and whitespace to a bare repo-relative path.
    static func normalize(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespaces)
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// True when two repo-relative paths refer to the same file or one is a directory
    /// ancestor of the other — compared componentwise so `src` never matches `src2/x`.
    ///
    /// Allocation-free: callers run this in `held × unmerged`-shaped loops (the lock reconcile
    /// poll most of all), and the previous `split(separator:)` pair allocated two substring
    /// arrays per comparison — enough to pin the main thread for tens of seconds per pass on a
    /// heavily diverged trunk. Byte-wise UTF-8 comparison keeps `split`'s semantics (empty
    /// components from repeated slashes are skipped) without any allocation.
    static func pathsOverlap(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        let ua = a.utf8, ub = b.utf8
        let slash = UInt8(ascii: "/")
        var i = ua.startIndex, j = ub.startIndex
        while true {
            while i < ua.endIndex, ua[i] == slash { i = ua.index(after: i) }
            while j < ub.endIndex, ub[j] == slash { j = ub.index(after: j) }
            // One side exhausted ⇒ its components are a prefix of the other's ⇒ overlap.
            if i == ua.endIndex || j == ub.endIndex { return true }
            while true {
                let aBoundary = i == ua.endIndex || ua[i] == slash
                let bBoundary = j == ub.endIndex || ub[j] == slash
                if aBoundary || bBoundary {
                    // Both components must end together, or one is a strict prefix of the
                    // other within a component (`src` vs `src2`) — not an overlap.
                    if aBoundary != bBoundary { return false }
                    break
                }
                if ua[i] != ub[j] { return false }
                i = ua.index(after: i)
                j = ub.index(after: j)
            }
        }
    }
}

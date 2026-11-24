import Foundation

/// Parses a linked worktree's `.git` file.
///
/// A **linked** git worktree (what `GitWorktreeManager` creates via `git worktree add`) has a `.git`
/// *file*, `gitdir: <path>`, naming its per-worktree git dir `<repo>/.git/worktrees/<name>`. That
/// file lives in a folder an agent can write, so its content never decides anything the app does
/// on the host: the scratch container's mounts come from the parent container's recorded roots
/// (`ScratchContainerMounts`), the gate's git directory is the project's recorded one, and host
/// git finds its location through `HostGitLocationResolver`
/// (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.5 and 3.8). What remains here
/// is the pure parsing of the pointer.
public enum GitDirResolver {
    /// Parse a `.git`-file `gitdir: <path>` pointer, resolving a relative target against `base`.
    /// Internal for unit testing. Round 6d (item 12, review 10 S2-2): every cut and comparison by bytes
    /// (`HostPathBytes`): lines cut at LF and CR, spaces and tabs trimmed as bytes, the prefix compared as
    /// bytes, and the path made lexical by `HostPathBytes.lexical` (cut at 0x2F; `NSString`'s
    /// `standardizingPath` cuts at grapheme clusters on Linux, so `a/\u{301}b/..` lost a level). Nil for a
    /// path that climbs above `/`, holds a NUL, or is relative to a relative `base`.
    static func parseGitdirPointer(_ contents: String, relativeTo base: String) -> String? {
        let prefix = Array("gitdir:".utf8)
        for line in Array(contents.utf8).split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }) {
            let trimmed = trimmingSpaces(Array(line))
            guard trimmed.starts(with: prefix) else { continue }
            let path = trimmingSpaces(Array(trimmed[prefix.count...]))
            guard !path.isEmpty else { return nil }
            let text = String(decoding: path, as: UTF8.self)
            if path.first == HostPathBytes.slash { return standardized(text) }
            guard base.utf8.first == HostPathBytes.slash else { return nil }
            return standardized(base + "/" + text)
        }
        return nil
    }

    /// Spaces and tabs dropped from both ends, by bytes.
    private static func trimmingSpaces(_ bytes: [UInt8]) -> [UInt8] {
        var slice = bytes[...]
        while let first = slice.first, first == 0x20 || first == 0x09 { slice = slice.dropFirst() }
        while let last = slice.last, last == 0x20 || last == 0x09 { slice = slice.dropLast() }
        return Array(slice)
    }

    /// Collapse `.`/`..` components to a canonical absolute path by bytes; it leaves the path lexical (no
    /// symlink chasing).
    private static func standardized(_ path: String) -> String? {
        HostPathBytes.lexical(path)
    }
}

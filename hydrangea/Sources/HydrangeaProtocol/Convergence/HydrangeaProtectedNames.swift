/// H3 (h3-lane-fix-1, review S1-1): the names a lane path may not spell, written once for the capture side
/// (`LaneCapturer`), the follower's tree gate (`LaneReplica`'s `LaneTreeGate`) and anyone else in the package.
///
/// A follower's disk may fold names: HFS+ ignores some code points and ASCII case when it compares two names, and NTFS
/// (an SMB share served by Windows, an NTFS or FAT volume through a driver) drops trailing spaces and dots, cuts a name
/// at `:` (an alternate data stream) and knows 8.3 short names. So `.g\u{200C}it`, `.GIT`, `.git.`, `.git::$DATA` or
/// `git~1` may open the very `.git` of the follower's checkout. This is git's own rule for a tree entry with
/// `core.protectHFS` and `core.protectNTFS` on (`verify_path` in `read-cache.c`; `is_hfs_dotgit` and `next_hfs_char` in
/// `utf8.c`; `is_ntfs_dotgit` in `path.c`; read at git v2.47.0), ported exactly for `.git` and generalised to any
/// protected name, so that a first component `.nucleic` of a root lane is refused under the same folding. The 8.3 short
/// name `git~1` is refused only for `.git`, as git does; no short name is computed for any other name.
///
/// No public declaration: package-internal on purpose.
package enum HydrangeaProtectedNames {
    /// The repository's own directory (or, in a linked worktree, its `gitdir:` file).
    package static let gitDirectory = ".git"
    /// The folder under a project checkout where the app keeps its worktrees, its nvrsion trunk and composer
    /// attachments (`<repoRoot>/.nucleic/`): never lane content of a root lane.
    package static let nucleicDirectory = ".nucleic"

    private static let dot: UInt8 = 0x2E
    private static let space: UInt8 = 0x20
    private static let colon: UInt8 = 0x3A
    private static let slash: UInt8 = 0x2F
    private static let backslash: UInt8 = 0x5C
    /// git's 8.3 short name of `.git` (`is_ntfs_dotgit`), compared ASCII case-insensitively.
    private static let gitShortName: [UInt8] = Array("git~1".utf8)

    /// The code points HFS+ ignores when it compares names: git's `next_hfs_char` list, exactly.
    private static let hfsIgnorable: Set<UInt32> = [
        0x200C, 0x200D, 0x200E, 0x200F,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x206A, 0x206B, 0x206C, 0x206D, 0x206E, 0x206F,
        0xFEFF,
    ]

    /// Whether one path component (no `/`) is `.git` in any spelling a folding disk takes for it.
    package static func isGitDirectory<S: StringProtocol>(_ component: S) -> Bool {
        spells(component, gitDirectory)
    }

    /// Whether some `/`-separated component of `path` is `.git` in any such spelling.
    package static func hasGitComponent(_ path: String) -> Bool {
        components(path).contains { isGitDirectory($0) }
    }

    /// Whether `path`'s first components spell `prefix`'s components, one by one, under the reserved-name folding
    /// (`spellsReserved`): a path equal to the prefix, or below it. An empty prefix matches nothing.
    package static func hasPrefix(_ path: String, _ prefix: [String]) -> Bool {
        guard !prefix.isEmpty else { return false }
        let parts = components(path)
        guard parts.count >= prefix.count else { return false }
        return zip(parts, prefix).allSatisfy { spellsReserved($0.0, $0.1) }
    }

    /// h3-sdk-fix-4-p1 (lane review 2, S1-B): whether `path` names a PROPER ancestor of `prefix` (fewer components,
    /// each spelling the prefix's under `spellsReserved`): `wt` for the reserved base `wt/repo`. Such a path may be a
    /// directory, never a link or a file (the gate's rule).
    package static func isProperAncestor(_ path: String, of prefix: [String]) -> Bool {
        let parts = components(path)
        guard !parts.isEmpty, parts.count < prefix.count else { return false }
        return zip(parts, prefix).allSatisfy { spellsReserved($0.0, $0.1) }
    }

    /// h3-sdk-fix-4-p1 (lane review 2, S1-B): whether `component` may open the reserved folder `name` on a follower's
    /// disk: git's HFS+/NTFS spellings (`spells`), or the same name once both are folded as a default macOS volume
    /// folds them (`HydrangeaPathBytes.fold`: canonical decomposition and Unicode case folding, so the Kelvin sign is
    /// `k`, the long s is `s`, `É` is `e\u{301}`). `spells` alone compares a non-ASCII code point exactly and never
    /// lets one match an ASCII letter, so `My\u{212A}it` passed for `MyKit`.
    package static func spellsReserved<S: StringProtocol>(_ component: S, _ name: String) -> Bool {
        if spells(component, name) { return true }
        // Cheap answer for the common case (every listed path's first component passes here): two ASCII names fold to
        // their ASCII lowercase, which `spells` already compared.
        if component.utf8.allSatisfy({ $0 < 0x80 }), name.utf8.allSatisfy({ $0 < 0x80 }) { return false }
        return HydrangeaPathBytes.sameFolded(component, name)
    }

    /// `path` cut at every `/` BYTE, as the kernel cuts it (empty components kept). Never `String.split(separator:)`,
    /// which cuts at `Character`s: a `/` followed by a combining mark (`"l/\u{301}x"`) is one grapheme cluster there,
    /// so that split leaves `l/\u{301}x` whole, while `openat` walks `l` and follows it if it is a link. A `/` byte
    /// never occurs inside a multi-byte UTF-8 sequence, so each piece decodes as it was. h3-sdk-fix-4-p1: kept under
    /// this name for its callers; it is `HydrangeaPathBytes.components`.
    package static func components(_ path: String) -> [String] {
        HydrangeaPathBytes.components(path)
    }

    /// Whether `String.split(separator: "/")` (by `Character`) cuts `path` where the kernel does: false when some `/`
    /// merges with the combining mark after it. A caller that splits by `Character` must refuse such a path.
    package static func splitsAsTheKernelDoes(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).count == components(path).count
    }

    /// Whether `component` is `name` on a disk that folds names as HFS+ or NTFS does:
    /// - HFS+ (`is_hfs_dot_generic`): with the ignorable code points dropped and ASCII case folded, exactly `name`.
    ///   UTF-8 that git's `pick_one_utf8_char` calls malformed ends the name there, as in git (so `.git` followed by a
    ///   malformed byte is `.git`, and a malformed byte inside it is not).
    /// - NTFS (`is_ntfs_dotgit`): `name` in any ASCII case, or for `.git` the short name `git~1`, followed only by
    ///   spaces and dots up to the end, a `:` (what follows is a stream name) or a `\`. With `core.protectNTFS` git
    ///   also checks the text after every `\` inside a component (Windows takes it for a separator), and so does this.
    package static func spells<S: StringProtocol>(_ component: S, _ name: String) -> Bool {
        guard let first = component.utf8.first, let lead = name.utf8.first else { return false }
        let shortName = name == gitDirectory
        // Cheap answer for the common case (every listed path passes here), before anything is copied: an ASCII
        // first byte that can start neither spelling, and no `\`.
        if first < 0x80, lower(first) != lower(lead), !(shortName && lower(first) == gitShortName[0]),
            !component.utf8.contains(backslash)
        {
            return false
        }
        let bytes = Array(component.utf8)
        let wanted = Array(name.utf8)
        if isHFSSpelling(bytes, of: name) { return true }
        var start = 0
        while true {
            if isNTFSSpelling(bytes, from: start, of: wanted, shortName: shortName) { return true }
            guard let next = bytes[start...].firstIndex(of: backslash) else { return false }
            start = next + 1
        }
    }

    /// `is_hfs_dot_generic`, the needle being the whole of `name` (git compares the leading `.` first, then the rest:
    /// the same sequence).
    private static func isHFSSpelling(_ bytes: [UInt8], of name: String) -> Bool {
        var offset = 0
        var stopped = false
        // `next_hfs_char`: the next code point HFS+ does not ignore; 0 at the end, at a NUL, or at malformed UTF-8,
        // after which git reads no further (it has set its pointer to NULL), and neither does this.
        func next() -> UInt32 {
            while !stopped {
                guard let picked = pickOneUTF8(bytes, at: offset) else {
                    stopped = true
                    return 0
                }
                offset += picked.length
                if picked.value == 0 {
                    stopped = true
                    return 0
                }
                if hfsIgnorable.contains(picked.value) { continue }
                return picked.value
            }
            return 0
        }
        for expected in name.unicodeScalars {
            let scalar = next()
            if expected.value < 0x80 {
                // git: a code point above 127 never matches an ASCII needle character; `tolower` otherwise.
                guard scalar < 0x80, lower(UInt8(scalar)) == lower(UInt8(expected.value)) else { return false }
            } else {
                guard scalar == expected.value else { return false }
            }
        }
        // After the name: the end (or malformed input, which reads as the end), or git's `is_dir_sep` (`/` off
        // Windows), which a component never holds.
        let after = next()
        return after == 0 || after == UInt32(slash)
    }

    /// `is_ntfs_dotgit`, generalised: from `start`, `name` (ASCII case folded) or, for `.git`, `git~1`; then only
    /// spaces and dots until the end, `/`, `\` or `:`.
    private static func isNTFSSpelling(_ bytes: [UInt8], from start: Int, of name: [UInt8], shortName: Bool) -> Bool {
        func at(_ index: Int) -> UInt8 { index < bytes.count ? bytes[index] : 0 }
        func matches(_ expected: [UInt8]) -> Bool {
            expected.indices.allSatisfy { lower(at(start + $0)) == lower(expected[$0]) }
        }
        var index: Int
        if matches(name) {
            index = start + name.count
        } else if shortName, matches(gitShortName) {
            index = start + gitShortName.count
        } else {
            return false
        }
        while true {
            let c = at(index)
            if c == 0 || c == slash || c == backslash || c == colon { return true }
            if c != dot && c != space { return false }
            index += 1
        }
    }

    /// git's `pick_one_utf8_char` on a NUL-terminated string (the bytes past the end read as NUL): the code point and
    /// its length, or nil where git calls the input malformed (a bad continuation, an overlong form, a surrogate,
    /// U+FFFE or U+FFFF, above U+10FFFF, a stray continuation or a lead byte above 0xF4).
    private static func pickOneUTF8(_ bytes: [UInt8], at offset: Int) -> (value: UInt32, length: Int)? {
        func at(_ k: Int) -> UInt32 { offset + k < bytes.count ? UInt32(bytes[offset + k]) : 0 }
        let s0 = at(0)
        if s0 < 0x80 { return (s0, 1) }
        if (s0 & 0xE0) == 0xC0 {
            let s1 = at(1)
            guard (s1 & 0xC0) == 0x80, (s0 & 0xFE) != 0xC0 else { return nil }
            return (((s0 & 0x1F) << 6) | (s1 & 0x3F), 2)
        }
        if (s0 & 0xF0) == 0xE0 {
            let s1 = at(1)
            let s2 = at(2)
            guard (s1 & 0xC0) == 0x80, (s2 & 0xC0) == 0x80,
                !(s0 == 0xE0 && (s1 & 0xE0) == 0x80),
                !(s0 == 0xED && (s1 & 0xE0) == 0xA0),
                !(s0 == 0xEF && s1 == 0xBF && (s2 & 0xFE) == 0xBE)
            else { return nil }
            return (((s0 & 0x0F) << 12) | ((s1 & 0x3F) << 6) | (s2 & 0x3F), 3)
        }
        if (s0 & 0xF8) == 0xF0 {
            let s1 = at(1)
            let s2 = at(2)
            let s3 = at(3)
            guard (s1 & 0xC0) == 0x80, (s2 & 0xC0) == 0x80, (s3 & 0xC0) == 0x80,
                !(s0 == 0xF0 && (s1 & 0xF0) == 0x80),
                !(s0 == 0xF4 && s1 > 0x8F), s0 <= 0xF4
            else { return nil }
            return (((s0 & 0x07) << 18) | ((s1 & 0x3F) << 12) | ((s2 & 0x3F) << 6) | (s3 & 0x3F), 4)
        }
        return nil
    }

    private static func lower(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }
}

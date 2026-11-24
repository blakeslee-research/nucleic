import Foundation

// Byte-exact path helpers (H3 fix round 6d, `.orchestra-notes/h3-review-10-bytes.md` section 7).
//
// Why bytes. The kernel cuts a path at the byte 0x2F and compares names byte by byte (APFS then folds; see `isProtectedName`).
// Swift's `String` works in grapheme clusters and canonical equivalence, which hides a `/` in two ways:
// - AFTER the slash: a name that starts with a combining mark, ZWJ or spacing mark (U+0301, U+200D, U+093F, ...) merges
//   with the `/` before it, so `"l/\u{301}x".split(separator: "/")` gives ONE piece and `contains(Character("/"))` is false;
// - BEFORE the slash: a name that ends with a Prepend code point (U+0600, U+0D4E, U+110BD, ...) merges with the `/` after it.
// And `==`, `hasPrefix`, `Set` and `Dictionary` on `String` take the precomposed and the decomposed spelling of a name as
// equal, which git (it stores bytes) and ext4 do not. Every function here works on the UTF-8 view of a `String` (or on
// `[UInt8]`): no `Character`-level cut or comparison, and no Foundation path or URL API.
//
// Where a path comes from matters too: take paths from `realpath`, `readdir` or git's own output, never from
// `URL(fileURLWithPath:).path` or `fileSystemRepresentation`, which DECOMPOSE on Apple platforms (review 10, 1c), so the
// result is not byte-equal to the `String` it was built from.

/// The byte-exact path helpers. Pure: no file system access.
enum HostPathBytes {
    /// `/`.
    static let slash: UInt8 = 0x2F
    /// NUL, the end of a C string and git's `-z` separator.
    static let nul: UInt8 = 0x00
    /// `.`.
    static let dot: UInt8 = 0x2E
    /// `-`.
    static let dash: UInt8 = 0x2D

    // MARK: Cutting

    /// The pieces of `path` between the bytes 0x2F, and only there (never at a grapheme cluster boundary).
    ///
    /// Empty pieces are KEPT unless `omittingEmpty` is true: a leading `/` gives a leading `""`, a trailing `/` a trailing
    /// `""`, and `//` an empty piece between. `""` gives `[""]` (or `[]` when omitting). A slice of valid UTF-8 cut at the
    /// ASCII byte 0x2F is itself valid UTF-8, so no piece is ever altered.
    ///
    /// Example: `components("/a/\u{301}b//c/")` is `["", "a", "\u{301}b", "", "c", ""]` (`String.split` gives `a/\u{301}b`
    /// as one piece).
    static func components(_ path: String, omittingEmpty: Bool = false) -> [String] {
        Array(path.utf8).split(separator: slash, omittingEmptySubsequences: omittingEmpty).map { piece in
            String(decoding: piece, as: UTF8.self)
        }
    }

    /// The same cut on raw bytes (a name from `readdir`, a line of git's output that may not be UTF-8).
    ///
    /// Example: `components(bytes: [0x61, 0x2F, 0xFF])` is `[[0x61], [0xFF]]`.
    static func components(bytes: [UInt8], omittingEmpty: Bool = false) -> [[UInt8]] {
        bytes.split(separator: slash, omittingEmptySubsequences: omittingEmpty).map(Array.init)
    }

    /// True when `name` is ONE usable path component: not empty, no byte 0x2F, no NUL, and not `.` or `..` by bytes.
    ///
    /// `.\u{301}` and `..\u{301}` are components (the kernel takes them as names too). Example: `isComponent("l/\u{301}x")`
    /// is false (`String.contains("/")` answers false for it); `isComponent("caf\u{E9}")` is true.
    static func isComponent(_ name: String) -> Bool {
        isComponent(bytes: Array(name.utf8))
    }

    /// `isComponent` on raw bytes.
    static func isComponent(bytes name: [UInt8]) -> Bool {
        guard !name.isEmpty, !name.contains(slash), !name.contains(nul) else { return false }
        return name != [dot] && name != [dot, dot]
    }

    /// True when `path` is relative (does not start with 0x2F) and is at least `minComponents` components, each one
    /// `isComponent` (so no empty piece: no leading, trailing or doubled `/`, no `.`, no `..`).
    ///
    /// Example: `isPlainRelative("sessions/2026/x.jsonl", minComponents: 2)` is true;
    /// `isPlainRelative("sessions/../\u{301}q\u{600}/../x.jsonl")` is false (review 10, S1-1).
    static func isPlainRelative(_ path: String, minComponents: Int = 1) -> Bool {
        let bytes = Array(path.utf8)
        guard bytes.first != slash else { return false }
        let pieces = bytes.split(separator: slash, omittingEmptySubsequences: false)
        guard pieces.count >= max(minComponents, 1) else { return false }
        return pieces.allSatisfy { isComponent(bytes: Array($0)) }
    }

    /// `path` with `.` and empty components dropped and each `..` removing the component before it, cut at 0x2F only.
    ///
    /// An absolute `path` gives an absolute result (`"/"` for the root); a relative one a relative result (`"."` when
    /// nothing is left). Nil when a `..` would climb above the start (above `/`, or above the first component of a
    /// relative path), and nil when `path` holds a NUL or is empty. Never touches the file system, so a `..` after a link
    /// is resolved lexically (as git and `realpath` do not): use it only where the components are then checked one by one
    /// or compared with `realpath`.
    ///
    /// Examples: `lexical("/r/a/\u{301}b/../c")` is `"/r/a/c"` (a cluster cut gives `/r/c`); `lexical("/r/../..")` is nil;
    /// `lexical("a/./b//")` is `"a/b"`.
    static func lexical(_ path: String) -> String? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, !bytes.contains(nul) else { return nil }
        guard let parts = lexicalComponents(bytes: bytes) else { return nil }
        let joined = parts.joined(separator: [slash])
        if bytes.first == slash { return String(decoding: [slash] + joined, as: UTF8.self) }
        return parts.isEmpty ? "." : String(decoding: Array(joined), as: UTF8.self)
    }

    /// The components `lexical` keeps, in order (none for `/`); nil exactly when `lexical` is nil.
    ///
    /// Example: `lexicalComponents("/r/./a/../b")` is `["r", "b"]`.
    static func lexicalComponents(_ path: String) -> [String]? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, !bytes.contains(nul) else { return nil }
        return lexicalComponents(bytes: bytes)?.map { String(decoding: $0, as: UTF8.self) }
    }

    private static func lexicalComponents(bytes: [UInt8]) -> [[UInt8]]? {
        var result: [[UInt8]] = []
        for piece in bytes.split(separator: slash, omittingEmptySubsequences: true) {
            if piece.elementsEqual([dot]) { continue }
            if piece.elementsEqual([dot, dot]) {
                guard !result.isEmpty else { return nil }
                result.removeLast()
                continue
            }
            result.append(Array(piece))
        }
        return result
    }

    /// The path above `path`'s last component, cut at 0x2F: `"/a/b"` gives `"/a"`, `"/a"` gives `"/"`, `"a/b"` gives
    /// `"a"`; nil for `"/"`, for a single relative component and for `""`. `path` as `lexical` returns it (one trailing
    /// `/` is ignored).
    ///
    /// Example: `parent("/r/x\u{600}/y")` is `"/r/x\u{600}"` (`NSString.deletingLastPathComponent` on Linux gives `/r`).
    static func parent(_ path: String) -> String? {
        var bytes = Array(path.utf8)
        if bytes.count > 1, bytes.last == slash { bytes.removeLast() }
        guard let index = bytes.lastIndex(of: slash) else { return nil }
        if index == 0 { return bytes.count == 1 ? nil : "/" }
        return String(decoding: bytes[..<index], as: UTF8.self)
    }

    /// The bytes after the last 0x2F (one trailing `/` ignored); `path` itself when it has none; `""` for `"/"`.
    ///
    /// Example: `lastComponent("/r/a/\u{301}x")` is `"\u{301}x"` (`NSString.lastPathComponent` on Linux gives `a/\u{301}x`).
    static func lastComponent(_ path: String) -> String {
        var bytes = Array(path.utf8)
        if bytes.count > 1, bytes.last == slash { bytes.removeLast() }
        guard let index = bytes.lastIndex(of: slash) else { return String(decoding: bytes, as: UTF8.self) }
        return String(decoding: bytes[(index + 1)...], as: UTF8.self)
    }

    // MARK: Containment and equality

    /// True exactly when `path`'s bytes equal `root`'s, or begin with `root`'s bytes followed by the byte 0x2F.
    ///
    /// Both must be absolute and already normalised (`lexical`, or `realpath`'s output); nothing is folded, so fold both
    /// sides first where a case-insensitive volume must be modelled. `root` `"/"` holds every absolute path. Example:
    /// `isInside("/r/\u{301}x", root: "/r")` is true (`hasPrefix("/r/")` says false); `isInside("/r/e\u{301}", root:
    /// "/r/\u{E9}")` is false (`hasPrefix` says true); `isInside("/rx", root: "/r")` is false.
    static func isInside(_ path: String, root: String) -> Bool {
        let rootBytes = Array(root.utf8)
        if rootBytes == [slash] { return path.utf8.first == slash }
        let pathBytes = Array(path.utf8)
        guard pathBytes.starts(with: rootBytes) else { return false }
        return pathBytes.count == rootBytes.count || pathBytes[rootBytes.count] == slash
    }

    /// `isInside` without equality: `path` lies strictly below `root`. Example: `isStrictlyInside("/r", root: "/r")` is
    /// false; `isStrictlyInside("/r/a", root: "/r")` is true; `isStrictlyInside("/a", root: "/")` is true.
    static func isStrictlyInside(_ path: String, root: String) -> Bool {
        isInside(path, root: root) && !same(path, root)
    }

    /// The components of `path` below `root` (cut at 0x2F, empties dropped), when `isInside(path, root:)`; `[]` when they
    /// are the same; nil otherwise. Same preconditions as `isInside`.
    ///
    /// Example: `components(of: "/b/\u{E9}/x", below: "/b")` is `["\u{E9}", "x"]`; with `below: "/b/e\u{301}"` it is nil.
    static func components(of path: String, below root: String) -> [String]? {
        guard isInside(path, root: root) else { return nil }
        let rootCount = Array(root.utf8) == [slash] ? 0 : root.utf8.count
        let rest = Array(path.utf8).dropFirst(rootCount)
        return rest.split(separator: slash, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Byte equality of two paths or names: what the kernel on ext4 and git's index compare. Use it instead of `==`
    /// wherever a path or name is a key or is compared with a listed name.
    ///
    /// Example: `same("\u{E9}", "e\u{301}")` is false (`==` says true); `same("a", "a")` is true.
    static func same(_ left: String, _ right: String) -> Bool {
        left.utf8.elementsEqual(right.utf8)
    }

    /// `same` for optionals: nil equals only nil (the rule of `ResolverPath.sameBytes`, which this replaces).
    static func same(_ left: String?, _ right: String?) -> Bool {
        guard let left, let right else { return left == nil && right == nil }
        return same(left, right)
    }

    /// The bytes of a path or name as a `Set` element or `Dictionary` key: two keys are equal exactly when the bytes are,
    /// so the precomposed and the decomposed spelling of a name are DIFFERENT keys (a `Set<String>` merges them).
    ///
    /// Example: `Set([PathKey("\u{E9}"), PathKey("e\u{301}")]).count` is 2.
    struct PathKey: Hashable, Sendable, Comparable {
        let bytes: [UInt8]

        init(_ path: String) {
            bytes = Array(path.utf8)
        }

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        /// The bytes as a `String` when they are valid UTF-8; nil otherwise (never a U+FFFD substitute).
        var string: String? {
            HostPathBytes.validUTF8(bytes)
        }

        /// Byte order, as `ls` in the C locale sorts.
        static func < (left: PathKey, right: PathKey) -> Bool {
            left.bytes.lexicographicallyPrecedes(right.bytes)
        }
    }

    // MARK: Single-byte tests

    /// True when the first byte of `operand` is `-` (0x2D): git would read it as an option. A leading combining mark
    /// after the dash (`-\u{301}x`) does not hide it, as `hasPrefix("-")` does.
    ///
    /// Example: `startsWithDash("-\u{301}x")` is true; `startsWithDash("\u{2212}x")` (MINUS SIGN) is false.
    static func startsWithDash(_ operand: String) -> Bool {
        operand.utf8.first == dash
    }

    /// True when `text` holds the byte 0x00. The kernel and git stop at it (`withCString` of `"abc\0def"` is `abc`), so a
    /// path or name holding one is refused, never cut.
    ///
    /// Example: `containsNUL("abc\u{0}def")` is true.
    static func containsNUL(_ text: String) -> Bool {
        text.utf8.contains(nul)
    }

    // MARK: Protected names, as a default macOS volume folds them

    /// True when `name` names the same folder as the ASCII name `protected` on a default (case-insensitive) APFS volume.
    ///
    /// The rule, per code point after canonical decomposition, is Unicode SIMPLE case folding: ASCII letters in either case;
    /// U+017F LATIN SMALL LETTER LONG S for `s`; U+212A KELVIN SIGN for `k` (it decomposes canonically to `K`). Nothing
    /// else maps to an ASCII letter under simple folding or a one-code-point canonical decomposition, so any other non-ASCII
    /// code point (a combining mark, U+0130, U+0131, a ligature such as U+FB06, a fullwidth letter, an HFS+ ignorable such as
    /// U+200C or U+FEFF) makes the name different, which is what review 10's experiments found on APFS (1b). Bytes that are
    /// not valid UTF-8 never match (APFS refuses such names). `protected` must be ASCII; a non-ASCII `protected` matches
    /// only its own bytes.
    ///
    /// Relation to git's rule (`IndexName` in `HostGitIndexGuard.swift`, a port of `verify_path` with `core.protectHFS` and
    /// `core.protectNTFS`): for `.git` that rule refuses a SUPERSET of this one: every spelling this function matches, plus
    /// the HFS+ ignorable spellings (`.g\u{200C}it`) and the NTFS short names (`git~1`, trailing dots and spaces). Use
    /// `GitIndexFile.isAllowedName(_:sparseDirectory:)` (internal; `IndexName` itself is private) where git's own protection
    /// of `.git` is the question; use this where the question is "is this the folder APFS will open for that name" (`hooks`,
    /// `objects`, `config`, `.nucleic`, `worktrees`, ...). The two never disagree in the unsafe direction for `.git`.
    ///
    /// Examples: `isProtectedName("HOOK\u{17F}", "hooks")` is true; `isProtectedName("\u{212A}eys", "keys")` is true;
    /// `isProtectedName(".G\u{130}T", ".git")` is false; `isProtectedName("objec\u{FB06}", "objects")` is false.
    static func isProtectedName(_ name: String, _ protected: String) -> Bool {
        isProtectedName(bytes: Array(name.utf8), protected)
    }

    /// `isProtectedName` on raw bytes (a name from `readdir`).
    static func isProtectedName(bytes name: [UInt8], _ protected: String) -> Bool {
        let target = Array(protected.utf8)
        guard target.allSatisfy({ $0 < 0x80 }) else { return name == target }
        guard let text = validUTF8(name) else { return false }
        var index = target.startIndex
        for scalar in text.unicodeScalars {
            guard index < target.endIndex, let folded = simpleFoldToASCII(scalar),
                  folded == asciiLowercase(target[index])
            else { return false }
            index += 1
        }
        return index == target.endIndex
    }

    /// The ASCII byte (lower case) a code point folds to under simple case folding after canonical decomposition, or nil
    /// when it folds to no ASCII byte.
    private static func simpleFoldToASCII(_ scalar: Unicode.Scalar) -> UInt8? {
        switch scalar.value {
        case 0x00...0x7F: return asciiLowercase(UInt8(scalar.value))
        case 0x017F: return 0x73    // ſ -> s
        case 0x212A: return 0x6B    // Kelvin sign -> K -> k
        default: return nil
        }
    }

    private static func asciiLowercase(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }

    /// A key that is equal for two names a default APFS volume treats as one: canonical decomposition, then lower case
    /// with U+017F as `s`; returned as bytes (`PathKey`), so it is never compared by canonical equivalence again.
    ///
    /// Exact for names made of ASCII, U+017F and U+212A (see `isProtectedName`) and for canonical equivalence. For other
    /// letters it uses Unicode's lower-case mapping, which differs from APFS's folding for a few letters (final sigma,
    /// Cherokee); such a key merges or splits a rare spelling. Use it for "same folder?" keys where merging more is the
    /// safe side, never as a path to open. Example: `apfsFoldKey("Projects") == apfsFoldKey("project\u{17F}")` and
    /// `apfsFoldKey("\u{E9}") == apfsFoldKey("E\u{301}")`.
    static func apfsFoldKey(_ name: String) -> PathKey {
        // `decomposedStringWithCanonicalMapping` is Unicode normalisation (NFD), not a path API, and gives the same result
        // on every platform.
        var bytes: [UInt8] = []
        for scalar in name.decomposedStringWithCanonicalMapping.unicodeScalars {
            if let ascii = simpleFoldToASCII(scalar) {
                bytes.append(ascii)
            } else {
                bytes.append(contentsOf: Array(scalar.properties.lowercaseMapping.utf8))
            }
        }
        return PathKey(bytes: bytes)
    }

    // MARK: git's `-z` output

    /// One NUL-separated piece of git's `-z` output: text when its bytes are valid UTF-8, else the bytes as they came.
    enum Piece: Hashable, Sendable {
        case text(String)
        case bytes([UInt8])

        /// The text; nil for a piece that is not valid UTF-8.
        var string: String? {
            if case .text(let value) = self { return value }
            return nil
        }
    }

    /// `output` cut at the byte 0x00 only. A final NUL ends the last record, so no empty piece follows it; an empty piece
    /// between two NULs is kept (it is a field of the record). No decoding: a name that is not UTF-8 stays as its bytes.
    ///
    /// Example: `splitAtNUL([0x61, 0, 0xCC, 0x81, 0x62, 0])` is `[[0x61], [0xCC, 0x81, 0x62]]` (`String.split(separator:
    /// "\0")` merges the mark into the NUL's cluster and gives one piece).
    static func splitAtNUL<Bytes: Sequence>(_ output: Bytes) -> [[UInt8]] where Bytes.Element == UInt8 {
        var bytes = Array(output)
        guard !bytes.isEmpty else { return [] }
        if bytes.last == nul { bytes.removeLast() }
        return bytes.split(separator: nul, omittingEmptySubsequences: false).map(Array.init)
    }

    /// `splitAtNUL`, each piece decoded: `.text` when valid UTF-8, `.bytes` otherwise. Never substitutes U+FFFD: the caller
    /// decides what an undecodable name means (refuse it, or carry the bytes).
    ///
    /// Example: `pieces(of: [0x61, 0, 0x61, 0xFF, 0])` is `[.text("a"), .bytes([0x61, 0xFF])]`.
    static func pieces<Bytes: Sequence>(of output: Bytes) -> [Piece] where Bytes.Element == UInt8 {
        splitAtNUL(output).map { piece in
            if let text = validUTF8(piece) { return .text(text) }
            return .bytes(piece)
        }
    }

    /// `splitAtNUL` as strings, or nil when any piece is not valid UTF-8 (for a caller that refuses the whole listing).
    ///
    /// Example: `names(of: Data("a\u{0}b\u{0}".utf8))` is `["a", "b"]`.
    static func names<Bytes: Sequence>(of output: Bytes) -> [String]? where Bytes.Element == UInt8 {
        var result: [String] = []
        for piece in splitAtNUL(output) {
            guard let text = validUTF8(piece) else { return nil }
            result.append(text)
        }
        return result
    }

    /// `bytes` as a `String` when they are valid UTF-8 (no overlong form, no surrogate, nothing cut short); nil otherwise.
    /// Decodes, then checks that the result's UTF-8 is the input: a repair with U+FFFD never round-trips.
    static func validUTF8<Bytes: Collection>(_ bytes: Bytes) -> String? where Bytes.Element == UInt8 {
        let decoded = String(decoding: bytes, as: UTF8.self)
        return decoded.utf8.elementsEqual(bytes) ? decoded : nil
    }

    // MARK: Handing a path to the kernel

    /// The bytes to hand to `open`, `openat`, `lstat`, `mkdir` and the like: `path`'s own UTF-8 followed by one NUL; nil
    /// when `path` holds a NUL (the kernel would see only the part before it).
    ///
    /// Never use Foundation's `fileSystemRepresentation` (or `URL.withUnsafeFileSystemRepresentation`, or
    /// `URL(fileURLWithPath:).path`) for this: on Apple platforms they DECOMPOSE (`/r/\u{E9}` becomes `/r/e\u{301}`), so
    /// the bytes differ from the string checked, from `realpath`'s and `readdir`'s spelling, and from git's index.
    ///
    /// Example: `kernelPath("/r/\u{E9}")` is `[0x2F, 0x72, 0x2F, 0xC3, 0xA9, 0x00]` as `CChar`s.
    static func kernelPath(_ path: String) -> [CChar]? {
        guard !containsNUL(path) else { return nil }
        return path.utf8.map { CChar(bitPattern: $0) } + [0]
    }

    /// Calls `body` with `kernelPath(path)`; nil (and `body` not called) when `path` holds a NUL.
    static func withKernelPath<Result>(
        _ path: String, _ body: (UnsafePointer<CChar>) throws -> Result
    ) rethrows -> Result? {
        guard let bytes = kernelPath(path) else { return nil }
        return try bytes.withUnsafeBufferPointer { buffer -> Result? in
            guard let base = buffer.baseAddress else { return nil }
            return try body(base)
        }
    }
}

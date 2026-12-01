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

    /// A key that is equal for two names a default APFS volume treats as one; returned as bytes (`PathKey`), so it is
    /// never compared by canonical equivalence again. Use it for "same folder?" and "inside?" keys, never as a path to open.
    ///
    /// Round 6k (H3-D214; RJ3-1, measured on APFS, facts3 §A): FULL case folding, as APFS does: `ß`/`ss`, `ẞ`/`ss`, the
    /// ligatures (`ﬀ`/`ff`, `ﬁ`/`fi`, `ﬆ`/`st`), `ŉ`/`ʼn`, `և`/`եւ`, `µ`/`μ` and U+1C80-U+1C88 (the Cyrillic forms) are
    /// one name on APFS, and one key here. The rule, per scalar of the canonical decomposition (NFD) of `name`:
    /// 0. BEFORE the decomposition: a scalar of `kernelOnlyDecomposition` (a canonical decomposition the kernel applies and
    ///    Foundation's NFD lacks; round 6l) is replaced by its decomposed spelling, so both spellings get one key;
    /// 1. ASCII (lower case), U+017F as `s` and U+212A as `k` (`simpleFoldToASCII`, as `isProtectedName`);
    /// 1b. U+0131 (dotless `ı`) as itself (round 6l, below);
    /// 2. else the explicit table `caseFoldOnly` (the simple folds that lower-casing misses);
    /// 3. else the full fold: for each scalar of its lower-case mapping, for each scalar of THAT one's upper-case mapping,
    ///    the scalars of the lower-case mapping (Swift's per-scalar mappings are the FULL ones: `ß` upper-cases to `SS`).
    /// When step 3 changed any scalar (gave other scalars than the lower-case mapping alone), the collected text is
    /// decomposed (NFD) once more before its UTF-8 bytes form the key; otherwise the bytes are taken as collected, so every
    /// name the round-6j fold already handled alike keeps the same key, and an ASCII name costs what it cost before.
    ///
    /// Dotless `ı` (U+0131) keeps its own key (round 6l; RK1-1, measured: APFS keeps `i`/`ı` and `I`/`ı` as TWO
    /// names, because Unicode lists that mapping only as a Turkic special, which the kernel does not apply). Step 3 alone
    /// would merge them (`ı` → `I` → `i`), and `ProjectCloner.compare` asks this key whether a folder is inside the app's
    /// control folder, a question whose "yes" lets Delete Project remove the folder: a look-alike path spelled with `ı`
    /// must not count. Keeps apart, as APFS does: the ignorable code points (zero-width non-joiner, zero-width space,
    /// byte-order mark, soft hyphen), `I`/`İ` (U+0130, whose NFD is `I` + U+0307, one name with `i` + U+0307) and `i`/`ı`.
    /// What this key merges that the disk keeps apart: by measurement (facts4 A1, A6: 3,721 table pairs, 1,959 colliding
    /// single scalars), nothing known. What it keeps apart that the disk merges: by measurement, nothing known once
    /// `kernelOnlyDecomposition` is applied (that list is by measurement, not by proof).
    ///
    /// Examples: `apfsFoldKey("Projects") == apfsFoldKey("project\u{17F}")`, `apfsFoldKey("\u{E9}") ==
    /// apfsFoldKey("E\u{301}")`, `apfsFoldKey("a\u{3C2}") == apfsFoldKey("a\u{3C3}")`, `apfsFoldKey("stra\u{DF}e") ==
    /// apfsFoldKey("STRASSE")`, `apfsFoldKey("\u{B5}") == apfsFoldKey("\u{3BC}")` and `apfsFoldKey("\u{131}") !=
    /// apfsFoldKey("i")`.
    static func apfsFoldKey(_ name: String) -> PathKey {
        // `decomposedStringWithCanonicalMapping` is Unicode normalisation (NFD), not a path API, and gives the same result
        // on every platform. `Unicode.Scalar.Properties.lowercaseMapping`/`uppercaseMapping` are the standard library's
        // own Unicode tables (no ICU, no locale), the same on Darwin and Linux.
        var bytes: [UInt8] = []
        var changedByFullFold = false
        for scalar in decomposed(name).unicodeScalars {
            if let ascii = simpleFoldToASCII(scalar) {
                bytes.append(ascii)
            } else if scalar.value == 0x0131 {
                // Dotless i: kept as it is (its UTF-8, 0xC4 0xB1), not folded to `i` as step 3 would.
                bytes.append(contentsOf: [0xC4, 0xB1])
            } else if let folded = caseFoldOnly(scalar) {
                bytes.append(contentsOf: Array(String(Character(folded)).utf8))
            } else {
                let lower = scalar.properties.lowercaseMapping
                let folded = fullCaseFold(lower)
                if !folded.utf8.elementsEqual(lower.utf8) { changedByFullFold = true }
                bytes.append(contentsOf: Array(folded.utf8))
            }
        }
        guard changedByFullFold else { return PathKey(bytes: bytes) }
        // The collected bytes are valid UTF-8 (each piece is the UTF-8 of a `String`), so this decoding is lossless.
        let collected = String(decoding: bytes, as: UTF8.self)
        return PathKey(bytes: Array(collected.decomposedStringWithCanonicalMapping.utf8))
    }

    /// Round 6l: `name` in canonical decomposition (NFD), after each scalar of `kernelOnlyDecomposition` has been
    /// replaced by its decomposed spelling. The replacement comes BEFORE the NFD, so Foundation orders the marks that follow
    /// (`U+105C9 U+0323` and `U+105D2 U+0323 U+0307` meet at one text). A name with no byte of 0xF0 or more (every table
    /// scalar is a four-byte one; ASCII included) goes straight to the NFD, as before.
    private static func decomposed(_ name: String) -> String {
        guard name.utf8.contains(where: { $0 >= 0xF0 }) else { return name.decomposedStringWithCanonicalMapping }
        var replaced = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if let spelled = kernelOnlyDecomposition(scalar) {
                replaced.append(contentsOf: spelled.unicodeScalars)
            } else {
                replaced.append(scalar)
            }
        }
        return String(replaced).decomposedStringWithCanonicalMapping
    }

    /// Round 6l: the canonical decompositions the macOS kernel applies to a name and Foundation's
    /// `decomposedStringWithCanonicalMapping` lacks, so the whole letter and its parts are ONE name on disk but would be two
    /// keys. The entries come from the fold sweep of round 6k (`h3-int-6f-facts4.md` A4, measured on macOS 27.2: 3,721 table
    /// pairs, exactly two one-name pairs the key kept apart): U+105C9 (Todhri letter EI) to U+105D2 U+0307 and U+105E4
    /// (Todhri letter U) to U+105DA U+0307, both decomposed in Unicode 16 (UnicodeData 16.0.0). The list is by MEASUREMENT,
    /// not by proof: it is as long as the sweep found, and a Foundation that already decomposes these two changes nothing
    /// (the replaced text is decomposed again, to the same scalars). To add an entry, add one `case` line: the scalar, and
    /// its decomposed spelling. nil for every other scalar.
    static func kernelOnlyDecomposition(_ scalar: Unicode.Scalar) -> String? {
        switch scalar.value {
        case 0x105C9: return "\u{105D2}\u{0307}"
        case 0x105E4: return "\u{105DA}\u{0307}"
        default: return nil
        }
    }

    /// Round 6k (H3-D214): step 3 of `apfsFoldKey`, applied to a scalar's lower-case mapping `lower`: for each scalar `a`
    /// of `lower`, for each scalar `b` of `a`'s upper-case mapping, the scalars of `b`'s lower-case mapping. Examples:
    /// `ß` → `SS` → `ss`; `ﬁ` → `FI` → `fi`; `ŉ` → `ʼN` → `ʼn`; `և` → `ԵՒ` → `եւ`; `µ` → `Μ` → `μ`. (U+0131 never reaches this
    /// step: `apfsFoldKey` keeps it as it is.)
    private static func fullCaseFold(_ lower: String) -> String {
        var result = String.UnicodeScalarView()
        for small in lower.unicodeScalars {
            for capital in small.properties.uppercaseMapping.unicodeScalars {
                result.append(contentsOf: capital.properties.lowercaseMapping.unicodeScalars)
            }
        }
        return String(result)
    }

    /// Round 6j (H3-D209; S6i-3; measured on APFS, facts2 D): the code points whose simple CASE FOLD differs from their
    /// lower-case mapping (the lower-case mapping leaves each of them alone), so a case-insensitive APFS treats the two
    /// spellings as one name while `lowercaseMapping` kept two keys: U+03C2 (final sigma) to U+03C3, U+03D0 to U+03B2,
    /// U+03D1 to U+03B8, U+03D5 to U+03C6, U+03D6 to U+03C0, U+03F0 to U+03BA, U+03F1 to U+03C1, U+03F5 to U+03B5 and
    /// U+0345 (combining Greek ypogegrammeni) to U+03B9. Round 6k (H3-D214; RJ5-5, measured on APFS, facts3 §A): also
    /// U+00B5 (micro sign) to U+03BC, and U+1C80-U+1C88 (Cyrillic rounded and tall forms) to U+0432, U+0434, U+043E,
    /// U+0441, U+0442, U+0442, U+044A, U+0463 and U+A64B. Those ten are redundant with the full fold of `apfsFoldKey`
    /// (step 3 reaches the same scalars); kept as the explicit list of simple folds lower-casing misses. Applied to a
    /// scalar of the NFD text. U+0131 (dotless i) is NOT here: APFS keeps it apart from `i` (measured: two entries); it has
    /// its own arm in `apfsFoldKey` (round 6l), which keeps it as it is. nil for every other scalar.
    static func caseFoldOnly(_ scalar: Unicode.Scalar) -> Unicode.Scalar? {
        switch scalar.value {
        case 0x03C2: return Unicode.Scalar(UInt32(0x03C3))
        case 0x03D0: return Unicode.Scalar(UInt32(0x03B2))
        case 0x03D1: return Unicode.Scalar(UInt32(0x03B8))
        case 0x03D5: return Unicode.Scalar(UInt32(0x03C6))
        case 0x03D6: return Unicode.Scalar(UInt32(0x03C0))
        case 0x03F0: return Unicode.Scalar(UInt32(0x03BA))
        case 0x03F1: return Unicode.Scalar(UInt32(0x03C1))
        case 0x03F5: return Unicode.Scalar(UInt32(0x03B5))
        case 0x0345: return Unicode.Scalar(UInt32(0x03B9))
        case 0x00B5: return Unicode.Scalar(UInt32(0x03BC))
        case 0x1C80: return Unicode.Scalar(UInt32(0x0432))
        case 0x1C81: return Unicode.Scalar(UInt32(0x0434))
        case 0x1C82: return Unicode.Scalar(UInt32(0x043E))
        case 0x1C83: return Unicode.Scalar(UInt32(0x0441))
        case 0x1C84: return Unicode.Scalar(UInt32(0x0442))
        case 0x1C85: return Unicode.Scalar(UInt32(0x0442))
        case 0x1C86: return Unicode.Scalar(UInt32(0x044A))
        case 0x1C87: return Unicode.Scalar(UInt32(0x0463))
        case 0x1C88: return Unicode.Scalar(UInt32(0xA64B))
        default: return nil
        }
    }

    // MARK: Containment keys (round 6i, H3-D177; spelling audit SP-F1)

    /// The firmlinked names below `/System/Volumes/Data` that macOS also shows at the top of the disk (the measured
    /// `/usr/share/firmlinks` of macOS 27.2), in the folded spelling `apfsFoldKey` gives (they are ASCII, so folding is
    /// plain lower case). A fixed list: a newer macOS that adds a firmlink is a stated limit (H3-D177). Internal for tests.
    static let firmlinkedEntries: [String] = [
        "appleinternal", "applications", "library", "users", "volumes", "cores", "opt", "pkg", "private", "usr/local",
        "system/library/caches", "system/library/assets", "system/library/preinstalledassets",
        "system/library/assetsv2", "system/library/preinstalledassetsv2", "system/library/speech",
        "system/library/coreservices/coretypes.bundle/contents/library", "usr/libexec/cups", "usr/share/snmp",
    ]

    /// `apfsFoldKey("/System/Volumes/Data")`'s bytes, computed once: `/system/volumes/data` (20 bytes; the fold of ASCII
    /// is ASCII lower case, nothing decomposes).
    private static let dataVolumePrefix: [UInt8] = apfsFoldKey("/System/Volumes/Data").bytes

    /// The firmlinked entries as bytes, each preceded by `/` (so a match is `<prefix>/<entry>`).
    private static let firmlinkedEntryBytes: [[UInt8]] = firmlinkedEntries.map { [slash] + Array($0.utf8) }

    /// The containment key of `path`: `apfsFoldKey(path)`, then a leading `/system/volumes/data/<firmlinked entry>` (in
    /// the folded spelling) rewritten to `/<entry>` when the entry is followed by `/` or the end. Pure; no system call.
    ///
    /// Why (H3-D177, SP-F1, measured): `/Users/u/A` and `/System/Volumes/Data/Users/u/A` name one folder through a
    /// firmlink, not a link, so `realpath` keeps whichever spelling it was given; without this rewrite a project nested in
    /// an agent-writable root under the other spelling was compared as outside it (and could be exempt). Every
    /// containment question (the root index, `HostGitTrustWalk.isInsideAny`, the owners' union filter) folds both sides
    /// through this one function, so roots and asked paths agree whatever spelling either came in. Equality of NAMES
    /// keeps `apfsFoldKey`.
    ///
    /// Examples: `containmentKey("/System/Volumes/Data/Users/u/A")` equals `containmentKey("/Users/u/A")`;
    /// `containmentKey("/System/Volumes/Data/Other/x")` keeps its prefix; `containmentKey("/System/Volumes/Data/Usersx")`
    /// keeps its prefix (the entry must end at `/` or the end).
    static func containmentKey(_ path: String) -> PathKey {
        let folded = apfsFoldKey(path).bytes
        let prefix = dataVolumePrefix
        guard folded.count > prefix.count, folded.starts(with: prefix) else { return PathKey(bytes: folded) }
        let rest = folded[prefix.count...]
        for entry in firmlinkedEntryBytes where rest.starts(with: entry) {
            let end = rest.startIndex + entry.count
            if end == rest.endIndex || rest[end] == slash {
                return PathKey(bytes: Array(rest))
            }
        }
        return PathKey(bytes: folded)
    }

    /// Round 6j (H3-D208; S6i-2): the short names (each `/<entry>`, folded) that a root whose containment key is `key`
    /// also holds through the firmlinks: for every entry `e` whose long name `/system/volumes/data/<e>` has `key` as a
    /// prefix by whole components (equal to it, or followed by `/` there), `/<e>`. A root `/System/Volumes/Data` (or
    /// `/System`, `/System/Volumes`, `/System/Volumes/Data/usr`, `/System/Volumes/Data/System/Library`) holds
    /// `/System/Volumes/Data/Users/u/B`, and so it holds `/Users/u/B`, which `containmentKey` rewrites to a key none of
    /// those roots is a prefix of. A root that is the single byte `/` or empty holds everything already: `[]`. Pure.
    static func firmlinkAliases(ofRootKey key: [UInt8]) -> [[UInt8]] {
        guard key.count > 1 else { return [] }
        var aliases: [[UInt8]] = []
        for entry in firmlinkedEntryBytes {
            let long = dataVolumePrefix + entry
            guard long.starts(with: key), long.count == key.count || long[key.count] == slash else { continue }
            aliases.append(entry)
        }
        return aliases
    }

    /// Round 6k (H3-D215; RJ5-2): the other firmlink spelling of the absolute path `path`, or nil. Pure; no system call.
    ///
    /// Components are cut at 0x2F (empty ones dropped). (i) When there are at least four, the first three fold
    /// (`apfsFoldKey`) to `system`, `volumes`, `data` and the components after them begin with a firmlinked entry
    /// (`firmlinkedEntries`, each split at `/`, compared component by component on folded bytes, whole components): the
    /// path without those three components. (ii) Else, when the leading components begin with a firmlinked entry the same
    /// way: `/System/Volumes/Data/` followed by the path. (iii) Else (a relative path, `/`, any other folder) nil. The
    /// returned components keep their GIVEN bytes (nothing is folded in the result: the runner hashes raw bytes).
    ///
    /// Examples: `firmlinkTwin("/System/Volumes/Data/Users/u/R/.git")` is `"/Users/u/R/.git"` and back;
    /// `firmlinkTwin("/private/tmp/x")` is `"/System/Volumes/Data/private/tmp/x"`; `firmlinkTwin("/tmp/x")` is nil (`/tmp`
    /// is a link, not a firmlinked entry); `firmlinkTwin("/System/Volumes/Data/Other/x")` is nil.
    static func firmlinkTwin(_ path: String) -> String? {
        guard path.utf8.first == slash else { return nil }
        let parts = components(path, omittingEmpty: true)
        let volumePrefix: [[UInt8]] = [Array("system".utf8), Array("volumes".utf8), Array("data".utf8)]
        if parts.count >= 4,
           zip(parts.prefix(3), volumePrefix).allSatisfy({ apfsFoldKey($0).bytes == $1 }),
           beginsWithFirmlinkedEntry(parts.dropFirst(3)) {
            return "/" + parts.dropFirst(3).joined(separator: "/")
        }
        if beginsWithFirmlinkedEntry(parts[...]) {
            return "/System/Volumes/Data/" + parts.joined(separator: "/")
        }
        return nil
    }

    /// The firmlinked entries, each as its folded components (`usr/local` is `[usr, local]`).
    private static let firmlinkedEntryComponents: [[[UInt8]]] = firmlinkedEntries.map { entry in
        components(bytes: Array(entry.utf8), omittingEmpty: true)
    }

    /// True when the first components of `parts`, folded, are the components of one firmlinked entry (whole components).
    private static func beginsWithFirmlinkedEntry(_ parts: ArraySlice<String>) -> Bool {
        firmlinkedEntryComponents.contains { entry in
            parts.count >= entry.count
                && zip(parts.prefix(entry.count), entry).allSatisfy { apfsFoldKey($0).bytes == $1 }
        }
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

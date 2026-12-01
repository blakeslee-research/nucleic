import Foundation

/// H3 (h3-sdk-fix-4-p1; review h3-review-10-bytes section 7, lane review 2 section 3): the package's ONE set of
/// byte-exact path helpers. A path is what the kernel sees: a sequence of bytes cut at the byte 0x2F, and nothing
/// else. Swift's `Character`-level API does not see it that way:
/// - a `/` merges into one grapheme cluster with an Extend, ZWJ or SpacingMark code point AFTER it (`"l/\u{301}x"`) or
///   with a Prepend code point BEFORE it (`"l\u{600}/x"`), so `split(separator: "/")`, `firstIndex(of: "/")`,
///   `hasPrefix(root + "/")` and `lastIndex(of: "/")` miss that slash, while `openat` walks through it;
/// - `==`, `hasPrefix`, `Set` and `Dictionary` on `String` treat canonically equivalent spellings (`\u{E9}` and
///   `e\u{301}`) as one, while ext4 and git keep two names (APFS keeps one entry);
/// - corelibs Foundation's `NSString` path API (`lastPathComponent`, `pathComponents`, `standardizingPath`) cuts at
///   clusters on Linux.
/// Everything here works on the UTF-8 view or on `[UInt8]`: no Foundation path or URL API, no `Character` cut or
/// comparison. The one exception is `fold`, which compares a NAME with a protected or reserved name the way a default
/// macOS volume does; it never cuts a path.
///
/// The app has a twin, `HostPathBytes` (NucleicCore), written from the same design with the same function names where
/// possible. No public declaration: package-internal on purpose.
package enum HydrangeaPathBytes {
    package static let slash: UInt8 = 0x2F
    package static let nul: UInt8 = 0x00
    private static let dot: UInt8 = 0x2E
    private static let dash: UInt8 = 0x2D

    // MARK: Cutting

    /// `path` cut at every 0x2F byte, empty pieces kept (`"a//b/"` gives `a`, ``, `b`, ``). A 0x2F byte never occurs
    /// inside a multi-byte UTF-8 sequence, so each piece of a `String` decodes exactly as it was.
    package static func components(_ path: String) -> [String] {
        path.utf8.split(separator: slash, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    /// `bytes` cut at every 0x2F byte, empty pieces kept.
    package static func components(_ bytes: [UInt8]) -> [[UInt8]] {
        bytes.split(separator: slash, omittingEmptySubsequences: false).map(Array.init)
    }

    /// `path`'s non-empty pieces between 0x2F bytes (`"/a//b/"` gives `a`, `b`).
    package static func nonEmptyComponents(_ path: String) -> [String] {
        path.utf8.split(separator: slash, omittingEmptySubsequences: true).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    /// The last non-empty piece of `path` ("" for a path of slashes only, or an empty one).
    package static func lastComponent(_ path: String) -> String {
        nonEmptyComponents(path).last ?? ""
    }

    /// Everything before the last 0x2F byte of `path` (trailing slashes ignored first): `a/b/c` gives `a/b`, `/a` gives
    /// `/`, `a` gives nil (no slash: no parent named in the path).
    package static func parent(_ path: String) -> String? {
        var bytes = Array(path.utf8)
        while bytes.count > 1, bytes.last == slash { bytes.removeLast() }
        guard let cut = bytes.lastIndex(of: slash) else { return nil }
        if cut == 0 { return "/" }
        return String(decoding: bytes[..<cut], as: UTF8.self)
    }

    /// Every proper prefix of a relative `path` that ends before a 0x2F byte, shortest first (`a/b/c` gives `a`,
    /// `a/b`). A merged slash is still a cut here.
    package static func ancestors(_ path: String) -> [String] {
        let bytes = Array(path.utf8)
        var result: [String] = []
        for index in bytes.indices where bytes[index] == slash && index > 0 {
            result.append(String(decoding: bytes[..<index], as: UTF8.self))
        }
        return result
    }

    // MARK: Tests on bytes

    /// Whether `name` is ONE usable path component: not empty, no 0x2F, no NUL, and not `.` or `..` (compared as
    /// bytes: `.\u{301}` is a name of its own for the kernel too).
    package static func isComponent<S: StringProtocol>(_ name: S) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, !bytes.contains(slash), !bytes.contains(nul) else { return false }
        return bytes != [dot] && bytes != [dot, dot]
    }

    /// Whether `bytes` is one usable component (`isComponent`'s rule on raw bytes).
    package static func isComponent(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty, !bytes.contains(slash), !bytes.contains(nul) else { return false }
        return bytes != [dot] && bytes != [dot, dot]
    }

    /// Whether `text` holds a NUL byte (which the kernel takes as the end of the path, so a check on the whole
    /// `String` and the call on its C form would see two different paths).
    package static func containsNUL<S: StringProtocol>(_ text: S) -> Bool {
        text.utf8.contains(nul)
    }

    /// Whether `text` starts with the byte `-` (an option, for a program reading its arguments).
    package static func startsWithDash<S: StringProtocol>(_ text: S) -> Bool {
        text.utf8.first == dash
    }

    /// Byte equality: `\u{E9}` and `e\u{301}` are DIFFERENT here, as they are for ext4 and git.
    package static func same<A: StringProtocol, B: StringProtocol>(_ a: A, _ b: B) -> Bool {
        a.utf8.elementsEqual(b.utf8)
    }

    /// Whether `path` is `root` or lies below it: `path`'s bytes are `root`'s, or `root`'s followed by 0x2F (a root
    /// ending in 0x2F, `/` included, needs only its own bytes as the prefix). Lexical: normalise both first
    /// (`lexical`) where `.`, `..` or doubled slashes may occur.
    package static func isInside(_ path: String, _ root: String) -> Bool {
        same(path, root) || isStrictlyInside(path, root)
    }

    /// Whether `path` lies strictly below `root` (`isInside`, but never equal).
    package static func isStrictlyInside(_ path: String, _ root: String) -> Bool {
        let prefix = root.utf8.last == slash ? Array(root.utf8) : Array(root.utf8) + [slash]
        return path.utf8.count > prefix.count && path.utf8.starts(with: prefix)
    }

    /// The part of `path` below `root` (no leading slash), "" when equal; nil when `path` is not inside `root`.
    package static func relative(_ path: String, below root: String) -> String? {
        if same(path, root) { return "" }
        guard isStrictlyInside(path, root) else { return nil }
        let prefix = root.utf8.last == slash ? root.utf8.count : root.utf8.count + 1
        return String(decoding: path.utf8.dropFirst(prefix), as: UTF8.self)
    }

    /// `path` normalised lexically, cut at bytes: empty and `.` pieces dropped, `..` removes the piece before it. Nil
    /// when a `..` would climb above the start (`a/../..`, `/..`) or the path holds a NUL. An absolute path stays
    /// absolute (`/` for the root itself); a relative one stays relative ("" for one that names its start). No link
    /// is resolved: this is spelling only.
    package static func lexical(_ path: String) -> String? {
        guard !containsNUL(path) else { return nil }
        let absolute = path.utf8.first == slash
        var kept: [Substring.UTF8View] = []
        for piece in path.utf8.split(separator: slash, omittingEmptySubsequences: true) {
            if piece.elementsEqual([dot]) { continue }
            if piece.elementsEqual([dot, dot]) {
                guard !kept.isEmpty else { return nil }
                kept.removeLast()
                continue
            }
            kept.append(piece)
        }
        var bytes: [UInt8] = absolute ? [slash] : []
        for (index, piece) in kept.enumerated() {
            if index > 0 { bytes.append(slash) }
            bytes.append(contentsOf: piece)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Keys

    /// A `Hashable` key holding a path's BYTES: the precomposed and the decomposed spelling of a name are two keys
    /// (a `String` key merges them). Sorted by bytes.
    package struct PathKey: Hashable, Comparable, Sendable, CustomStringConvertible {
        package let bytes: [UInt8]

        package init(_ path: String) { bytes = Array(path.utf8) }
        package init(bytes: [UInt8]) { self.bytes = bytes }

        /// The path as a `String` (lossless when the bytes are valid UTF-8, which they are for a key made from one).
        package var path: String { String(decoding: bytes, as: UTF8.self) }
        package var description: String { path }

        package static func < (lhs: PathKey, rhs: PathKey) -> Bool {
            lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
        }
    }

    /// The first key of `keys` that is `==` to `path` as a `String` (canonically equivalent) but differs from it in
    /// bytes; nil when `keys` holds `path`'s own bytes or no equivalent at all. The guard a table keyed by `String`
    /// (a stored or wire format that cannot change) needs before it takes `path`: a non-nil result means the table
    /// would merge two names the disk keeps apart.
    package static func equivalentKey<C: Collection>(_ path: String, in keys: C) -> String?
    where C.Element == String {
        guard let found = keys.first(where: { $0 == path }) else { return nil }
        return same(found, path) ? nil : found
    }

    // MARK: -z output

    /// `data` cut at every `separator` byte (git's `-z` output: NUL), a trailing separator ending the last piece and
    /// empty pieces dropped. Each piece is returned as BYTES: a name that is not valid UTF-8 (possible on Linux) is
    /// never turned into U+FFFD here. Callers decode with `string(_:)` and decide what an undecodable name means.
    package static func split<D: Sequence>(_ data: D, separator: UInt8 = 0) -> [[UInt8]] where D.Element == UInt8 {
        var pieces: [[UInt8]] = []
        var current: [UInt8] = []
        for byte in data {
            if byte == separator {
                if !current.isEmpty { pieces.append(current) }
                current = []
            } else {
                current.append(byte)
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// `bytes` as a `String` when they are valid UTF-8, else nil (never a repaired U+FFFD string: two different
    /// invalid names would become one).
    package static func string(_ bytes: [UInt8]) -> String? {
        // Decoding repairs invalid input to U+FFFD, so a round trip that changes the bytes means it was invalid.
        // (`String(validating:as:)` would say the same, but needs a newer Darwin than the package's floor.)
        let decoded = String(decoding: bytes, as: UTF8.self)
        return decoded.utf8.elementsEqual(bytes) ? decoded : nil
    }

    // MARK: Logging

    /// A peer's or an agent's text (a lane path, a link's text, a component) made safe for ONE log line or reason:
    /// control characters (C0, DEL, C1), format characters (bidirectional overrides, zero-width joiners, U+FEFF), line
    /// and paragraph separators, spaces other than U+0020, private-use, surrogate and unassigned code points are
    /// written `\u{XXXX}`, a backslash as `\\`; then the text is cut after `limit` code points with `…(+N more)`
    /// naming how many were left out. So a file name holding a newline or an escape sequence cannot forge a line or
    /// drive a terminal, and one of any length costs at most `limit` code points of the log.
    package static func printable<S: StringProtocol>(_ text: S, limit: Int = 120) -> String {
        var out = ""
        var shown = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            guard shown < limit else { continue }
            shown += 1
            if scalar == "\\" {
                out += "\\\\"
            } else if needsEscape(scalar) {
                out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        if total > shown { out += "…(+\(total - shown) more)" }
        return out
    }

    private static func needsEscape(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value < 0x20 || (scalar.value >= 0x7F && scalar.value < 0xA0) { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned:
            return true
        case .spaceSeparator:
            return scalar.value != 0x20
        default:
            return false
        }
    }

    // MARK: Folding

    /// The code points HFS+ ignores when it compares names (git's `next_hfs_char` list, as in `HydrangeaProtectedNames`).
    private static let hfsIgnorable: Set<UInt32> = [
        0x200C, 0x200D, 0x200E, 0x200F,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x206A, 0x206B, 0x206C, 0x206D, 0x206E, 0x206F,
        0xFEFF,
    ]

    /// h3-sdk-fix-10 (TW-S6i-3b, H3-D236; facts4 A4, measured on macOS 27.2 over 3,721 table pairs): the canonical
    /// decompositions APFS applies to a name and Foundation's `decomposedStringWithCanonicalMapping` lacks: U+105C9
    /// (Todhri letter EI) to U+105D2 U+0307 and U+105E4 (Todhri letter U) to U+105DA U+0307. The list is by MEASUREMENT,
    /// not by proof; a Foundation that already decomposes them changes nothing (the replaced text is decomposed again,
    /// to the same scalars). To add an entry, add one `case` line. nil for every other scalar.
    static func kernelOnlyDecomposition(_ scalar: Unicode.Scalar) -> String? {
        switch scalar.value {
        case 0x105C9: return "\u{105D2}\u{0307}"
        case 0x105E4: return "\u{105DA}\u{0307}"
        default: return nil
        }
    }

    /// One NAME (no `/`) as a folding Mac volume compares it: canonical decomposition, then Unicode case folding
    /// (which maps U+017F LONG S to `s` and U+212A KELVIN SIGN to `k`, both of which APFS takes for the ASCII letter),
    /// then decomposition again; HFS+'s ignored code points dropped. Two names whose folds are equal may open the same
    /// entry on APFS (case-insensitive, normalisation-insensitive) or HFS+. Wider than either volume (it also folds
    /// `ß` to `ss`): use it to REFUSE a name that may be a protected one, never to decide that two names are one.
    ///
    /// h3-sdk-fix-10 (TW-S6i-3b, H3-D236): before the first decomposition, each scalar of `kernelOnlyDecomposition` (a
    /// decomposition APFS applies and Foundation's NFD lacks) is replaced by its decomposed spelling, so the letter and
    /// its parts fold alike. Only a name holding a byte of 0xF0 or more is looked at (every such scalar is a four-byte
    /// one); any other name goes straight to the NFD as before. U+0131 is left to Foundation.
    package static func fold<S: StringProtocol>(_ name: S) -> String {
        let text = String(name)
        let decomposed: String
        if text.utf8.contains(where: { $0 >= 0xF0 }) {
            var replaced = String.UnicodeScalarView()
            for scalar in text.unicodeScalars {
                if let spelled = kernelOnlyDecomposition(scalar) {
                    replaced.append(contentsOf: spelled.unicodeScalars)
                } else {
                    replaced.append(scalar)
                }
            }
            decomposed = String(replaced).decomposedStringWithCanonicalMapping
        } else {
            decomposed = text.decomposedStringWithCanonicalMapping
        }
        let folded = decomposed.folding(options: [.caseInsensitive], locale: nil).decomposedStringWithCanonicalMapping
        var scalars = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars where !hfsIgnorable.contains(scalar.value) {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Whether two names may be one entry on a folding Mac volume (`fold` of each, compared as bytes).
    package static func sameFolded<A: StringProtocol, B: StringProtocol>(_ a: A, _ b: B) -> Bool {
        same(fold(a), fold(b))
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-7): a whole PATH as a folding volume may compare it, one key per path: an ASCII
    /// path lowercased byte by byte (what `fold` gives for ASCII, without Foundation), any other cut at 0x2F bytes and
    /// each component `fold`ed, joined at 0x2F. Two paths with equal keys may name one entry on a folding follower.
    /// The ONE key the lane's capture orders by (`LaneCapturer.foldKey`) and the replica's key guard compares with.
    /// Wider than any real volume (it inherits `fold`'s): use it to HOLD or ORDER, never to merge two names.
    package static func foldKey(_ path: String) -> String {
        if path.utf8.allSatisfy({ $0 < 0x80 }) {
            return String(decoding: path.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }, as: UTF8.self)
        }
        return components(path).map { fold($0) }.joined(separator: "/")
    }

    /// h3-sdk-int-4 (assigned correction one): a whole PATH by canonical equivalence only, one key per path: an ASCII
    /// path as it is, any other cut at 0x2F bytes and each component in its canonical decomposition, joined at 0x2F.
    /// Two paths have equal keys exactly when Swift's `String ==` takes them for one (a precomposed and a decomposed
    /// spelling), which a `String`-keyed table merges while ext4 and git keep two names. No letter case is folded:
    /// the replica's key guard on a follower whose volume keeps `Makefile` and `makefile` apart compares by this.
    package static func canonicalKey(_ path: String) -> String {
        if path.utf8.allSatisfy({ $0 < 0x80 }) { return path }
        return components(path).map { $0.decomposedStringWithCanonicalMapping }.joined(separator: "/")
    }
}

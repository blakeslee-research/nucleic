/// h3-sdk-fix-7 (item 6, H3-D157): the one byte rule that takes a `<scheme>://…` remote URL apart for what goes to
/// peers: `TransferGitProbe.normalizedRemote` (the manifest's comparison key) and `ProjectDescriptor
/// .publishableCloneURL` (the clone URL on presence cards) both use it, each keeping its own output form. By BYTES,
/// never by grapheme clusters, `URL` or `URLComponents` (whose treatment of a password holding `/` differs between
/// platforms); percent-encoding is not decoded. The input is already trimmed and holds no control byte (both callers
/// check that).
///
/// The rule, for a value holding `://` (h3-sdk-fix-8: the order is part of the rule; every check runs on the bytes
/// BEFORE anything is cut):
/// 1. no control byte (below 0x20, 0x7F) and no `\` anywhere; for a scheme other than `file` no space either; the
///    scheme (the bytes before the first `://`) is RFC 3986's: a letter, then letters, digits, `+`, `-` or `.`;
/// 2. the authority ends at the first `/` after the `://` (or at the end); a `?` or `#` in it refuses the value;
/// 3. for a scheme other than `file`, an `@` ANYWHERE after the authority (the path, the query, the fragment) refuses
///    the value: it can only be the end of a userinfo whose password holds `/`, `?` or `#`
///    (`https://user:12/34?x@host/r`); `file` has no userinfo: an `@` in its authority refuses it, in its path it is a
///    folder name;
/// 4. the userinfo is everything up to the authority's LAST `@` and is dropped; what is left is one host name (no `@`,
///    `/`, `:`, `[`, `]`, `%`, `\`, `?`, `#` or space; a `%` there would be an encoded userinfo) or a bracketed IPv6
///    literal, then an optional `:<digits>`, else refused (an authority that is empty or only userinfo, `user:password`
///    with no `@`, the first half of a password holding `/`); only `file` may have no host;
/// 5. only then is the path kept: for a scheme other than `file` cut at its first `?` or `#` (by 3 it holds no `@`);
///    for `file` a `?` or `#` in the path refuses and the path is kept whole.
///
/// No public declaration: package-internal on purpose. Foundation-free: bytes only.
package enum HydrangeaRemoteURLBytes {
    /// The pieces of a scheme URL that may be kept: never the userinfo, the query or the fragment.
    package struct SchemeParts: Equatable, Sendable {
        /// The scheme as written (not lower-cased).
        package let scheme: [UInt8]
        /// `file`, ASCII case-insensitive.
        package let isFile: Bool
        /// The authority after its LAST `@`: the host and, when given, `:<port>`; empty only for `file`.
        package let hostPort: [UInt8]
        /// From the authority's end (empty, or starting with `/`); cut at its first `?` or `#` (kept whole for `file`).
        package let path: [UInt8]
    }

    package enum Split: Equatable, Sendable {
        /// No `://` in it: the caller's scp-like and local-path rules apply.
        case notSchemeURL
        /// A scheme URL that cannot be taken apart without the risk of keeping a secret.
        case refused
        case parts(SchemeParts)
    }

    /// `bytes` taken apart by the rule above.
    package static func schemeURL(_ bytes: [UInt8]) -> Split {
        guard let separator = firstIndex(of: Array("://".utf8), in: bytes) else { return .notSchemeURL }
        let slash = UInt8(ascii: "/"), at = UInt8(ascii: "@")
        let question = UInt8(ascii: "?"), hash = UInt8(ascii: "#"), backslash = UInt8(ascii: "\\")
        let scheme = bytes[..<separator]
        guard isScheme(scheme) else { return .refused }
        let isFile = scheme.count == 4 && scheme.elementsEqual("file".utf8, by: { lower($0) == $1 })
        // 1: a control byte, DEL or a backslash anywhere (a reader may take `\` for `/`); a space too, except in a
        // folder name of a `file` URL.
        guard !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == backslash || ($0 == 0x20 && !isFile) })
        else { return .refused }
        let rest = bytes[(separator + 3)...]
        let authorityEnd = rest.firstIndex(of: slash) ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        guard !authority.contains(question), !authority.contains(hash) else { return .refused }
        let hostPort = authority.lastIndex(of: at).map { authority[($0 + 1)...] } ?? authority
        let fullPath = rest[authorityEnd...]
        if isFile {
            guard !authority.contains(at), hostPort.isEmpty || isHostPort(hostPort),
                !fullPath.contains(question), !fullPath.contains(hash)
            else { return .refused }
            return .parts(SchemeParts(
                scheme: Array(scheme), isFile: true, hostPort: Array(hostPort), path: Array(fullPath)))
        }
        // 3: on the whole path, query and fragment, BEFORE the cut below.
        guard !fullPath.contains(at), isHostPort(hostPort) else { return .refused }
        let path = fullPath.firstIndex(where: { $0 == question || $0 == hash }).map { fullPath[..<$0] } ?? fullPath
        return .parts(SchemeParts(
            scheme: Array(scheme), isFile: false, hostPort: Array(hostPort), path: Array(path)))
    }

    private static func lower(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }

    /// RFC 3986's scheme: a letter, then letters, digits, `+`, `-` or `.`.
    private static func isScheme(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard let first = bytes.first, (0x61...0x7A).contains(lower(first)) else { return false }
        return bytes.allSatisfy { byte in
            (0x61...0x7A).contains(lower(byte)) || (0x30...0x39).contains(byte) || byte == 0x2B || byte == 0x2D
                || byte == 0x2E
        }
    }

    /// One host name (no `@`, `/`, `:`, `[`, `]`, space, `?`, `#`, `\` or `%`), or a bracketed IPv6 literal, then an optional
    /// `:<digits>` port (digits only: `user:password` with no `@` is no host).
    private static func isHostPort(_ bytes: ArraySlice<UInt8>) -> Bool {
        var host = bytes
        var port: ArraySlice<UInt8> = []
        if bytes.first == UInt8(ascii: "[") {
            guard let close = bytes.firstIndex(of: UInt8(ascii: "]")), close > bytes.startIndex + 1 else { return false }
            let after = bytes[(close + 1)...]
            if let first = after.first {
                guard first == UInt8(ascii: ":") else { return false }
                port = after.dropFirst()
            }
            host = bytes[(bytes.startIndex + 1)..<close]
            guard host.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains(lower($0)) || $0 == 0x3A || $0 == 0x2E })
            else { return false }
        } else {
            if let portColon = bytes.firstIndex(of: UInt8(ascii: ":")) {
                host = bytes[..<portColon]
                port = bytes[(portColon + 1)...]
            }
            let forbidden: Set<UInt8> = [0x40, 0x2F, 0x3A, 0x5B, 0x5D, 0x20, 0x3F, 0x23, 0x5C, 0x25]
            guard !host.isEmpty, !host.contains(where: { forbidden.contains($0) }) else { return false }
        }
        return port.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// The first index of `needle` in `haystack`, by bytes.
    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for start in 0...(haystack.count - needle.count)
        where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return start
        }
        return nil
    }
}

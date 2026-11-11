// Entry bindings: where a vault entry may be used, and the rules that decide whether an origin
// is one of those places. Everything here fails closed: anything unclear is "no match".
//
// Hosts are lowercase ASCII A-labels (punycode). The executors convert a user-visible host to
// that form before they ask; a non-ASCII host is refused, never converted here.

// MARK: - Wire keys

/// One key set for every binding shape, so a web binding can be written into the same container
/// that carries its `type`.
fileprivate enum WireKey: String, CodingKey {
    case type, platform
    case scheme, host, port, match, path, allowInsecure
    case bundleID, teamID
    case executable, atspiName
}

// MARK: - Web binding

/// A web origin an entry may be filled on.
public struct VaultWebBinding: Sendable, Codable, Hashable {
    public enum Match: String, Codable, Sendable { case exactHost, registrableDomain }

    /// `"https"`, or `"http"` only with `allowInsecure`.
    public var scheme: String
    /// Lowercase ASCII A-labels, no trailing dot.
    public var host: String
    /// `nil` is the scheme's default port.
    public var port: Int?
    public var match: Match
    /// `nil` matches any path. Otherwise a segment prefix: `/app` matches `/app` and `/app/x`,
    /// never `/application`.
    public var path: String?
    public var allowInsecure: Bool

    public init(
        scheme: String = "https",
        host: String,
        port: Int? = nil,
        match: Match = .exactHost,
        path: String? = nil,
        allowInsecure: Bool = false
    ) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.match = match
        self.path = path
        self.allowInsecure = allowInsecure
    }

    // Hand-written so optional keys are absent when nil (or false), an unknown `match` fails with
    // an error that names the field and not the value, and the key set never varies.

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        try self.init(fields: container)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try encodeFields(into: &container)
    }

    fileprivate init(fields container: KeyedDecodingContainer<WireKey>) throws {
        let scheme = try container.decode(String.self, forKey: .scheme)
        let host = try container.decode(String.self, forKey: .host)
        let port = try container.decodeIfPresent(Int.self, forKey: .port)
        let path = try container.decodeIfPresent(String.self, forKey: .path)
        let allowInsecure = try container.decodeIfPresent(Bool.self, forKey: .allowInsecure) ?? false
        // A missing `match` reads as the narrowest rule, exact host.
        var match = Match.exactHost
        if let raw = try container.decodeIfPresent(String.self, forKey: .match) {
            guard let known = Match(rawValue: raw) else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: container.codingPath + [WireKey.match],
                        debugDescription: "unsupported value for field match"))
            }
            match = known
        }
        self.init(
            scheme: scheme, host: host, port: port, match: match, path: path,
            allowInsecure: allowInsecure)
    }

    fileprivate func encodeFields(into container: inout KeyedEncodingContainer<WireKey>) throws {
        try container.encode(scheme, forKey: .scheme)
        try container.encode(host, forKey: .host)
        try container.encodeIfPresent(port, forKey: .port)
        try container.encode(match.rawValue, forKey: .match)
        try container.encodeIfPresent(path, forKey: .path)
        if allowInsecure {
            try container.encode(true, forKey: .allowInsecure)
        }
    }
}

// MARK: - Binding

public enum VaultBinding: Sendable, Codable, Hashable {
    /// `{"type":"web", "scheme", "host", "port"?, "match", "path"?, "allowInsecure"?}`
    case web(VaultWebBinding)
    /// `{"type":"app", "platform":"macOS", "bundleID", "teamID"?}`
    case appMacOS(bundleID: String, teamID: String?)
    /// `{"type":"app", "platform":"linux", "executable", "atspiName"?}`
    case appLinux(executable: String, atspiName: String?)

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "web":
            self = .web(try VaultWebBinding(fields: container))
        case "app":
            let platform = try container.decode(String.self, forKey: .platform)
            switch platform {
            case "macOS":
                self = .appMacOS(
                    bundleID: try container.decode(String.self, forKey: .bundleID),
                    teamID: try container.decodeIfPresent(String.self, forKey: .teamID))
            case "linux":
                self = .appLinux(
                    executable: try container.decode(String.self, forKey: .executable),
                    atspiName: try container.decodeIfPresent(String.self, forKey: .atspiName))
            default:
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: container.codingPath + [WireKey.platform],
                        debugDescription: "unsupported value for field platform"))
            }
        default:
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: container.codingPath + [WireKey.type],
                    debugDescription: "unsupported value for field type"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        switch self {
        case .web(let web):
            try container.encode("web", forKey: .type)
            try web.encodeFields(into: &container)
        case .appMacOS(let bundleID, let teamID):
            try container.encode("app", forKey: .type)
            try container.encode("macOS", forKey: .platform)
            try container.encode(bundleID, forKey: .bundleID)
            try container.encodeIfPresent(teamID, forKey: .teamID)
        case .appLinux(let executable, let atspiName):
            try container.encode("app", forKey: .type)
            try container.encode("linux", forKey: .platform)
            try container.encode(executable, forKey: .executable)
            try container.encodeIfPresent(atspiName, forKey: .atspiName)
        }
    }
}

// MARK: - Validation

/// Why a web binding is refused. Names the field, the reason and, where it helps, a length. It
/// never carries a value: hosts, paths and schemes can reveal what a user keeps.
public struct VaultBindingValidationError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Field: String, Sendable { case scheme, host, port, path, match }
    public enum Reason: String, Sendable {
        case empty
        case unsupportedScheme
        case insecureSchemeNotAllowed
        case tooLong
        case containsUserinfo
        case notASCII
        case notLowercase
        case trailingDot
        case emptyLabel
        case labelTooLong
        case invalidCharacter
        case outOfRange
        case mustStartWithSlash
        case noRegistrableDomain
        case registrableDomainNeedsHTTPS
    }

    public var field: Field
    public var reason: Reason
    /// A length in bytes, for `tooLong` and `labelTooLong`; nil otherwise.
    public var length: Int?

    public init(field: Field, reason: Reason, length: Int? = nil) {
        self.field = field
        self.reason = reason
        self.length = length
    }

    public var description: String {
        var text = "binding.\(field.rawValue): \(reason.rawValue)"
        if let length { text += " (length \(length))" }
        return text
    }
}

extension VaultWebBinding {
    /// The longest binding path accepted, in bytes.
    public static let maxPathLength = 2048

    /// Checks the stored form: lowercase ASCII host with no trailing dot, no empty labels and no
    /// userinfo; scheme `https`, or `http` only with `allowInsecure`; a port in 1...65535; a path
    /// that starts with `/` when present. Also refuses a binding that could never match: a
    /// registrable-domain binding whose host has no registrable domain (a bare public suffix or an
    /// IP address), or one on `http`.
    public func validate() throws(VaultBindingValidationError) {
        switch scheme {
        case "https":
            break
        case "http":
            guard allowInsecure else {
                throw .init(field: .scheme, reason: .insecureSchemeNotAllowed)
            }
        default:
            throw .init(field: .scheme, reason: .unsupportedScheme, length: scheme.utf8.count)
        }

        try Self.validateHost(host)

        if let port {
            guard (1...65535).contains(port) else {
                throw .init(field: .port, reason: .outOfRange)
            }
        }

        if let path {
            guard path.utf8.first == UInt8(ascii: "/") else {
                throw .init(field: .path, reason: .mustStartWithSlash, length: path.utf8.count)
            }
            guard path.utf8.count <= Self.maxPathLength else {
                throw .init(field: .path, reason: .tooLong, length: path.utf8.count)
            }
            for byte in path.utf8 where byte < 0x20 || byte == 0x7f || byte == UInt8(ascii: "?")
                || byte == UInt8(ascii: "#") || byte == UInt8(ascii: "\\")
            {
                throw .init(field: .path, reason: .invalidCharacter, length: path.utf8.count)
            }
        }

        if match == .registrableDomain {
            guard scheme == "https" else {
                throw .init(field: .match, reason: .registrableDomainNeedsHTTPS)
            }
            guard PublicSuffixList.shared.registrableDomain(ofASCIIHost: host) != nil else {
                throw .init(field: .host, reason: .noRegistrableDomain, length: host.utf8.count)
            }
        }
    }

    private static func validateHost(_ host: String) throws(VaultBindingValidationError) {
        let bytes = Array(host.utf8)
        guard !bytes.isEmpty else { throw .init(field: .host, reason: .empty) }
        guard bytes.count <= 253 else {
            throw .init(field: .host, reason: .tooLong, length: bytes.count)
        }
        if bytes.contains(UInt8(ascii: "@")) {
            throw .init(field: .host, reason: .containsUserinfo, length: bytes.count)
        }
        if bytes.contains(where: { $0 >= 0x80 }) {
            throw .init(field: .host, reason: .notASCII, length: bytes.count)
        }
        if bytes.contains(where: { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") }) {
            throw .init(field: .host, reason: .notLowercase, length: bytes.count)
        }
        if bytes.last == UInt8(ascii: ".") {
            throw .init(field: .host, reason: .trailingDot, length: bytes.count)
        }
        var labelLength = 0
        for byte in bytes {
            if byte == UInt8(ascii: ".") {
                guard labelLength > 0 else {
                    throw .init(field: .host, reason: .emptyLabel, length: bytes.count)
                }
                labelLength = 0
                continue
            }
            let isLower = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")
            let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
            guard isLower || isDigit || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") else {
                throw .init(field: .host, reason: .invalidCharacter, length: bytes.count)
            }
            labelLength += 1
            guard labelLength <= 63 else {
                throw .init(field: .host, reason: .labelTooLong, length: labelLength)
            }
        }
        guard labelLength > 0 else {
            throw .init(field: .host, reason: .emptyLabel, length: bytes.count)
        }
    }
}

// MARK: - Origin

/// The place a fill is being asked for, as the executor read it from the page. The host is an
/// ASCII A-label host; the path is the URL path only (no query, no fragment).
public struct VaultOrigin: Sendable, Hashable {
    public var scheme: String
    public var host: String
    public var port: Int?
    public var path: String?

    public init(scheme: String, host: String, port: Int? = nil, path: String? = nil) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.path = path
    }
}

// MARK: - Matching

public enum VaultOriginMatcher {
    /// Whether `origin` is a place `binding` allows. Fails closed on anything malformed.
    ///
    /// - Scheme: must equal the binding's, and the binding's must be `https`, or `http` with
    ///   `allowInsecure`.
    /// - Port: compared after applying the scheme default (443 for https, 80 for http).
    /// - Host: the origin host is lowercased and one trailing dot is stripped; a non-ASCII host
    ///   never matches. `exactHost` needs equality. `registrableDomain` needs equal registrable
    ///   domains and never applies to `http`; a side with no registrable domain never matches.
    /// - Path: no binding path matches anything. Otherwise the origin path must equal it or
    ///   continue it at a segment boundary, and an origin with no path does not match.
    public static func matches(binding: VaultWebBinding, origin: VaultOrigin) -> Bool {
        // Scheme.
        guard binding.scheme == origin.scheme else { return false }
        let isInsecure: Bool
        switch binding.scheme {
        case "https":
            isInsecure = false
        case "http":
            guard binding.allowInsecure else { return false }
            isInsecure = true
        default:
            return false
        }

        // Port.
        let defaultPort = isInsecure ? 80 : 443
        let bindingPort = binding.port ?? defaultPort
        let originPort = origin.port ?? defaultPort
        guard (1...65535).contains(bindingPort), bindingPort == originPort else { return false }

        // Host.
        guard let originHost = normalizedHost(origin.host) else { return false }
        switch binding.match {
        case .exactHost:
            guard binding.host == originHost else { return false }
        case .registrableDomain:
            guard !isInsecure else { return false }
            let list = PublicSuffixList.shared
            guard
                let bindingDomain = list.registrableDomain(ofASCIIHost: binding.host),
                let originDomain = list.registrableDomain(ofASCIIHost: originHost),
                bindingDomain == originDomain
            else { return false }
        }

        // Path.
        return pathMatches(bindingPath: binding.path, originPath: origin.path)
    }

    /// Whether any web binding in `bindings` matches. App bindings never match a web origin.
    public static func matchesAny(bindings: [VaultBinding], origin: VaultOrigin) -> Bool {
        for binding in bindings {
            if case .web(let web) = binding, matches(binding: web, origin: origin) {
                return true
            }
        }
        return false
    }

    /// Whether the top-level page of a framed login form is one of an entry's `ssoOrigins`.
    ///
    /// Each entry is an origin, `https://accounts.example.com` or `https://accounts.example.com:8443`,
    /// or a bare host with an optional port (`accounts.example.com`), which means https. Matching
    /// is on exact host and port only (never by registrable domain), https only, and the path of
    /// `topOrigin` is not considered. An entry that does not parse is skipped.
    public static func matchesTop(ssoOrigins: [String], topOrigin: VaultOrigin) -> Bool {
        guard topOrigin.scheme == "https" else { return false }
        guard let topHost = normalizedHost(topOrigin.host) else { return false }
        let topPort = topOrigin.port ?? 443
        guard (1...65535).contains(topPort) else { return false }
        for entry in ssoOrigins {
            guard let parsed = parseSSOOrigin(entry) else { continue }
            if parsed.host == topHost, parsed.port == topPort { return true }
        }
        return false
    }

    // MARK: Helpers

    /// ASCII-only, lowercased, one trailing dot stripped, and well formed; otherwise nil.
    /// Lowercasing happens after the ASCII check so a non-ASCII character can never fold into an
    /// ASCII letter.
    private static func normalizedHost(_ host: String) -> String? {
        var bytes = Array(host.utf8)
        guard !bytes.contains(where: { $0 >= 0x80 }) else { return nil }
        for index in bytes.indices where bytes[index] >= UInt8(ascii: "A") && bytes[index] <= UInt8(ascii: "Z") {
            bytes[index] += 0x20
        }
        if bytes.last == UInt8(ascii: ".") { bytes.removeLast() }
        let result = String(decoding: bytes, as: UTF8.self)
        return PublicSuffixList.isWellFormedHost(result) ? result : nil
    }

    private static func pathMatches(bindingPath: String?, originPath: String?) -> Bool {
        guard let bindingPath else { return true }
        guard let originPath else { return false }
        let wanted = Array(bindingPath.utf8)
        let actual = Array(originPath.utf8)
        guard wanted.first == UInt8(ascii: "/"), isPlainPath(actual) else { return false }
        guard actual.starts(with: wanted) else { return false }
        if actual.count == wanted.count { return true }
        // Either the binding ends at a separator, or the origin continues with one.
        return wanted.last == UInt8(ascii: "/") || actual[wanted.count] == UInt8(ascii: "/")
    }

    /// A path with nothing that could hide a different path: it starts with `/`; it has no
    /// control byte, backslash, query or fragment mark; no `.` or `..` segment; and no
    /// percent-encoded dot, slash or backslash.
    private static func isPlainPath(_ bytes: [UInt8]) -> Bool {
        guard bytes.first == UInt8(ascii: "/") else { return false }
        var segmentStart = 0
        var index = 0
        while index <= bytes.count {
            if index == bytes.count || bytes[index] == UInt8(ascii: "/") {
                let segment = bytes[segmentStart..<index]
                if segment.elementsEqual([UInt8(ascii: ".")])
                    || segment.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")])
                {
                    return false
                }
                segmentStart = index + 1
                index += 1
                continue
            }
            let byte = bytes[index]
            if byte < 0x20 || byte == 0x7f || byte == UInt8(ascii: "\\")
                || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#")
            {
                return false
            }
            if byte == UInt8(ascii: "%") {
                guard index + 2 < bytes.count else { return false }
                let high = bytes[index + 1]
                let low = lowercased(bytes[index + 2])
                if (high == UInt8(ascii: "2") && (low == UInt8(ascii: "e") || low == UInt8(ascii: "f")))
                    || (high == UInt8(ascii: "5") && low == UInt8(ascii: "c"))
                {
                    return false
                }
            }
            index += 1
        }
        return true
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte + 0x20 : byte
    }

    private static func parseSSOOrigin(_ entry: String) -> (host: String, port: Int)? {
        var bytes = Array(entry.utf8)
        guard !bytes.isEmpty, !bytes.contains(where: { $0 >= 0x80 }) else { return nil }
        for index in bytes.indices where bytes[index] >= UInt8(ascii: "A") && bytes[index] <= UInt8(ascii: "Z") {
            bytes[index] += 0x20
        }
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix("https://") {
            text.removeFirst("https://".count)
        }
        // An origin is an authority only (this also refuses any other scheme, which has `//`): no path, query, fragment, userinfo or backslash.
        for byte in text.utf8 where byte == UInt8(ascii: "/") || byte == UInt8(ascii: "?")
            || byte == UInt8(ascii: "#") || byte == UInt8(ascii: "@") || byte == UInt8(ascii: "\\")
        {
            return nil
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        var port = 443
        if parts.count == 2 {
            let digits = Array(parts[1].utf8)
            guard !digits.isEmpty, digits.count <= 5,
                digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
                let value = Int(String(parts[1])), (1...65535).contains(value)
            else { return nil }
            port = value
        }
        guard let host = normalizedHost(String(parts[0])) else { return nil }
        return (host, port)
    }
}

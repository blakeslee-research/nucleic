import HydrangeaPublicSuffixData

/// A parsed public suffix list: the rules that say where a registrable domain starts.
///
/// The rule data is the bundled snapshot in `HydrangeaPublicSuffixData`; this file is the
/// parser and the lookup, and holds no list data of its own. The snapshot is parsed lazily, once,
/// on first use of `shared`.
///
/// Hosts are lowercase ASCII A-labels with no trailing dot. The lookup does not normalize: an
/// uppercase host, a host with a trailing dot, a non-ASCII host or an empty label is malformed and
/// has no registrable domain, so a caller that forgot to normalize fails closed rather than
/// matching by accident.
public struct PublicSuffixList: Sendable {
    /// The list parsed from the bundled snapshot. Lazy and initialized once.
    public static let shared = PublicSuffixList(rules: publicSuffixListSnapshot)

    /// Rules without a marker: `com`, `co.uk`, `github.io`.
    private let normalRules: Set<String>
    /// The parent of each wildcard rule: `ck` for `*.ck`.
    private let wildcardParents: Set<String>
    /// Exception rules without the `!`: `www.ck` for `!www.ck`.
    private let exceptionRules: Set<String>

    /// Rules read from the ICANN section (and from outside any section).
    public let icannRuleCount: Int
    /// Rules read from the private section (`github.io` and the like).
    public let privateRuleCount: Int

    private enum Section {
        case icann, priv
    }

    /// Parses list text in the upstream format: one rule per line, `//` comments, blank lines,
    /// `!` exception rules, leading `*.` wildcard rules, and the two `===BEGIN/END ... DOMAINS===`
    /// section markers. Both sections are loaded. Everything after the first whitespace on a rule
    /// line is ignored, as the list's own specification says. A malformed rule (uppercase,
    /// non-ASCII, empty label, a wildcard anywhere but first) is skipped, never half-applied.
    public init(rules text: String) {
        var normal = Set<String>()
        var wildcard = Set<String>()
        var exception = Set<String>()
        var icann = 0
        var priv = 0
        var section = Section.icann

        for line in text.split(separator: "\n") {
            guard let first = line.first else { continue }
            if first == "/" {
                if line.hasSuffix("===BEGIN PRIVATE DOMAINS===") {
                    section = .priv
                } else if line.hasSuffix("===END PRIVATE DOMAINS===") {
                    section = .icann
                }
                continue
            }
            guard
                let token = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
                    .first
            else { continue }
            var rule = String(token)
            var isException = false
            var isWildcard = false
            if rule.hasPrefix("!") {
                isException = true
                rule.removeFirst()
            } else if rule.hasPrefix("*.") {
                isWildcard = true
                rule.removeFirst(2)
            }
            guard PublicSuffixList.isWellFormedHost(rule) else { continue }
            if isException {
                exception.insert(rule)
            } else if isWildcard {
                wildcard.insert(rule)
            } else {
                normal.insert(rule)
            }
            switch section {
            case .icann: icann += 1
            case .priv: priv += 1
            }
        }
        self.normalRules = normal
        self.wildcardParents = wildcard
        self.exceptionRules = exception
        self.icannRuleCount = icann
        self.privateRuleCount = priv
    }

    /// The public suffix of `host` under the prevailing rule, or nil when `host` is malformed or
    /// an IP literal. When no rule matches, the implicit rule `*` applies and the suffix is the
    /// last label. The suffix of a host that is itself a public suffix is the host.
    public func publicSuffix(ofASCIIHost host: String) -> String? {
        guard let labels = PublicSuffixList.labels(ofDomainHost: host) else { return nil }
        let count = suffixLabelCount(labels)
        return labels.suffix(count).joined(separator: ".")
    }

    /// The registrable domain (public suffix plus one label), or nil when `host` is malformed, is
    /// an IP literal (v4, or bracketed v6) or is itself a public suffix.
    public func registrableDomain(ofASCIIHost host: String) -> String? {
        guard let labels = PublicSuffixList.labels(ofDomainHost: host) else { return nil }
        let count = suffixLabelCount(labels)
        guard count < labels.count else { return nil }
        return labels.suffix(count + 1).joined(separator: ".")
    }

    // MARK: - Lookup

    /// How many trailing labels form the public suffix. `labels` is non-empty and well formed.
    private func suffixLabelCount(_ labels: [String]) -> Int {
        let total = labels.count
        // Candidates run from the longest suffix (index 0) to the shortest (the last label).
        var candidates = [String](repeating: "", count: total)
        for index in 0..<total {
            candidates[index] = labels[index...].joined(separator: ".")
        }
        // An exception rule prevails over every other rule; its suffix drops the first label.
        for index in 0..<total where exceptionRules.contains(candidates[index]) {
            return total - index - 1
        }
        // Otherwise the rule with the most labels prevails.
        for index in 0..<total {
            if normalRules.contains(candidates[index]) {
                return total - index
            }
            // `*.ck` matches `x.ck` but not `ck`: the wildcard needs one label above its parent.
            if index + 1 < total, wildcardParents.contains(candidates[index + 1]) {
                return total - index
            }
        }
        // The implicit rule `*`.
        return 1
    }

    // MARK: - Host form

    /// The labels of a lowercase ASCII DNS host that is not an IP literal, or nil.
    private static func labels(ofDomainHost host: String) -> [String]? {
        guard isWellFormedHost(host) else { return nil }
        guard !looksLikeIPAddress(host) else { return nil }
        return host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }

    /// Lowercase `a-z 0-9 - _` labels of 1 to 63 bytes, separated by single dots, at most 253
    /// bytes in all. No trailing dot, no brackets, no colon, no userinfo.
    static func isWellFormedHost(_ host: String) -> Bool {
        let bytes = host.utf8
        guard !bytes.isEmpty, bytes.count <= 253 else { return false }
        var labelLength = 0
        for byte in bytes {
            if byte == UInt8(ascii: ".") {
                guard labelLength > 0 else { return false }
                labelLength = 0
                continue
            }
            let isLower = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")
            let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
            guard isLower || isDigit || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") else {
                return false
            }
            labelLength += 1
            guard labelLength <= 63 else { return false }
        }
        return labelLength > 0
    }

    /// True for a host a URL parser would read as an IPv4 address: a last label that is all
    /// decimal digits, or `0x` followed by hex digits. (A bracketed v6 literal is already refused
    /// by `isWellFormedHost`.)
    private static func looksLikeIPAddress(_ host: String) -> Bool {
        guard let lastLabel = host.split(separator: ".", omittingEmptySubsequences: false).last
        else { return false }
        let bytes = Array(lastLabel.utf8)
        guard !bytes.isEmpty else { return false }
        if bytes.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) {
            return true
        }
        if bytes.count >= 2, bytes[0] == UInt8(ascii: "0"), bytes[1] == UInt8(ascii: "x") {
            return bytes.dropFirst(2).allSatisfy {
                ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                    || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
            }
        }
        return false
    }
}

import Foundation

/// Scrubs secret-looking material out of a command label or argv string before it is written to a
/// `.public` log field. The command feed (``CommandSummary``) and the hydrashell trace both carry raw
/// argv, so `declare -x GITHUB_TOKEN=ghp_…` or `env GH_TOKEN=… gh api` would otherwise reach the
/// unified log in the clear. Two rules, applied in order:
///
///   * An assignment to a secret-named variable keeps its name and loses its value:
///     `NAME=value` → `NAME=<redacted>`. A name is secret when it contains one of ``secretNameMarkers``
///     (`TOKEN`, `SECRET`, `KEY`, `PASSWORD`, `PASSWD`, `CREDENTIAL`, `AUTH`, `COOKIE`), case-insensitively.
///     `--name=value` flags follow the same rule. `declare -x` and `export` put their assignments in the
///     same token shape, so the one rule covers them too.
///   * A token that starts with a credential prefix (``credentialPrefixes``: `ghp_`, `gho_`,
///     `github_pat_`, `sk-`, `xoxb-`, `AKIA`) is replaced with `<redacted>`, whatever name it sits under.
///
/// Ordinary assignments (`FOO=1`, `PATH=/usr/bin`) pass through unchanged. The helper is pure. Callers
/// still log the unredacted text only at a private privacy level, if they log it at all.
public enum CommandLabelRedaction {
    /// What a redacted value is replaced with.
    public static let placeholder = "<redacted>"

    /// Substrings that make a variable or flag name secret (matched case-insensitively).
    static let secretNameMarkers = [
        "TOKEN", "SECRET", "KEY", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH", "COOKIE",
        // The variable that carries the proxy lease key (`X-Hydrangea-Proxy-Lease: hpl1_…`) to a
        // spawned agent CLI, next to whatever other header lines the user set.
        "ANTHROPIC_CUSTOM_HEADERS",
    ]

    /// The prefix of a model-proxy lease key (`hpl1_` + base64url). Redacted wherever it appears,
    /// not only at the start of a token, and whatever name it sits under.
    static let leaseKeyPrefix = "hpl1_"

    /// The request header a lease key travels in; its value is redacted whatever it looks like.
    static let leaseKeyHeaderName = "x-hydrangea-proxy-lease:"

    /// Credential prefixes that are redacted wherever they start a token.
    static let credentialPrefixes = ["github_pat_", "ghp_", "gho_", "sk-", "xoxb-", "AKIA"]

    /// `text` with secret assignment values and credential-shaped tokens replaced by ``placeholder``.
    public static func redact(_ text: String) -> String {
        redactLeaseKeys(in: redactCredentialTokens(in: redactSecretAssignments(in: text)))
    }

    /// ``redact(_:)`` over an argv, joined with spaces the way the log lines join it.
    public static func redact(argv: [String]) -> String {
        redact(argv.joined(separator: " "))
    }

    // MARK: - Secret assignments

    private static func redactSecretAssignments(in text: String) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            // An assignment starts at the beginning of a word: the string's start, or after a separator.
            let atWordStart = i == 0 || isWordSeparator(chars[i - 1])
            if atWordStart, let match = secretAssignment(in: chars, at: i) {
                out += match.head + placeholder
                i = match.end
                continue
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    /// The `NAME=` (or `--NAME=`) head of a secret assignment starting at `start`, and the index just
    /// past its value. Nil when the word at `start` is not an assignment to a secret-named variable.
    private static func secretAssignment(in chars: [Character], at start: Int) -> (head: String, end: Int)? {
        var nameStart = start
        while nameStart < chars.count, chars[nameStart] == "-" { nameStart += 1 }
        guard nameStart < chars.count, isNameStart(chars[nameStart]) else { return nil }
        var equals = nameStart
        while equals < chars.count, isWordCharacter(chars[equals]) { equals += 1 }
        guard equals < chars.count, chars[equals] == "=" else { return nil }
        guard isSecretName(String(chars[nameStart..<equals])) else { return nil }
        return (String(chars[start...equals]), valueEnd(in: chars, from: equals + 1))
    }

    /// The index just past the value that begins at `start`: a quoted value runs to its closing quote,
    /// an unquoted one to the next whitespace or shell separator.
    private static func valueEnd(in chars: [Character], from start: Int) -> Int {
        var k = start
        if k < chars.count, chars[k] == "\"" || chars[k] == "'" {
            let quote = chars[k]
            k += 1
            while k < chars.count, chars[k] != quote { k += 1 }
            return min(k + 1, chars.count)
        }
        while k < chars.count, !isValueTerminator(chars[k]) { k += 1 }
        return k
    }

    private static func isSecretName(_ name: String) -> Bool {
        let upper = name.uppercased()
        return secretNameMarkers.contains { upper.contains($0) }
    }

    // MARK: - Credential-shaped tokens

    private static func redactCredentialTokens(in text: String) -> String {
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            // A prefix counts only at the start of a token, so `task-sk-notes` or `PAKIA…` are left alone.
            let startsToken = i == 0 || !isWordCharacter(chars[i - 1])
            if startsToken, let prefix = credentialPrefix(in: chars, at: i) {
                var end = i + prefix.count
                while end < chars.count, isWordCharacter(chars[end]) { end += 1 }
                if end > i + prefix.count {
                    out += placeholder
                    i = end
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func credentialPrefix(in chars: [Character], at i: Int) -> String? {
        credentialPrefixes.first { prefix in
            let end = i + prefix.count
            return end <= chars.count && String(chars[i..<end]) == prefix
        }
    }

    // MARK: - Lease keys

    /// Two rules, so a lease key cannot survive in any spelling a log line carries:
    ///   * the value after an `X-Hydrangea-Proxy-Lease:` header name (case-insensitive) is replaced,
    ///     up to whitespace, a quote or a backslash (a literal `\n` between header lines);
    ///   * an `hpl1_` followed by key characters is replaced wherever it starts, even inside a word.
    private static func redactLeaseKeys(in text: String) -> String {
        let chars = Array(text)
        let header = Array(leaseKeyHeaderName)
        let prefix = Array(leaseKeyPrefix)
        var out = ""
        var i = 0
        while i < chars.count {
            if i + header.count <= chars.count,
                String(chars[i..<(i + header.count)]).lowercased() == leaseKeyHeaderName
            {
                var valueStart = i + header.count
                out += String(chars[i..<valueStart])
                while valueStart < chars.count, chars[valueStart] == " " || chars[valueStart] == "\t" {
                    out.append(chars[valueStart])
                    valueStart += 1
                }
                var end = valueStart
                while end < chars.count, !chars[end].isWhitespace, !"\"'\\".contains(chars[end]) {
                    end += 1
                }
                if end > valueStart { out += placeholder }
                i = end
                continue
            }
            if i + prefix.count <= chars.count, Array(chars[i..<(i + prefix.count)]) == prefix {
                var end = i + prefix.count
                while end < chars.count, isWordCharacter(chars[end]) { end += 1 }
                if end > i + prefix.count {
                    out += placeholder
                    i = end
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    // MARK: - Character classes

    private static func isWordSeparator(_ c: Character) -> Bool {
        c.isWhitespace || ";&|()\"'`".contains(c)
    }

    private static func isValueTerminator(_ c: Character) -> Bool {
        c.isWhitespace || ";&|()".contains(c)
    }

    private static func isNameStart(_ c: Character) -> Bool {
        c.isLetter || c == "_"
    }

    /// Flag names may contain `-` (`--api-key`), and a credential's body may too (`xoxb-1234-…`), so
    /// one class covers both name and token characters.
    private static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "-"
    }
}

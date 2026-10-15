import Foundation

/// The command-agnostic half of parsing a Bash command for the approval UI: splitting a
/// command line into segments, tokenizing a segment with just enough shell-awareness to read
/// a subcommand/flags/operands, and pulling heredoc bodies out of the way. Shared by
/// ``GitCommandSummary`` (git ops) and ``ShellCommandSummary`` (the general `rm`/`git`
/// pipeline view) so there's one tokenizer, not two that drift.
public enum ShellLexer {
    /// Removes heredoc bodies from a command, returning the command with each heredoc region
    /// (the `<<'EOF'` operator through its closing delimiter) elided, plus the captured body
    /// text of each heredoc in order. This both keeps a heredoc body from being parsed as
    /// shell and recovers a commit message piped in via `git commit -F -`.
    ///
    /// Handles the common forms: `<<EOF`, `<<'EOF'`, `<<"EOF"`, and the indented `<<-EOF`
    /// (whose closing delimiter may be tab-indented).
    public static func stripHeredocs(_ command: String) -> (flattened: String, bodies: [String]) {
        let lines = command.components(separatedBy: "\n")
        var kept: [String] = []
        var bodies: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            guard let here = heredocStart(in: line) else {
                kept.append(line)
                index += 1
                continue
            }
            // Keep the operator line minus the `<<…DELIM` operator, so a `git commit … <<'EOF'`
            // still parses as a commit segment.
            kept.append(here.lineWithoutOperator)
            // Consume body lines up to the closing delimiter.
            var body: [String] = []
            index += 1
            while index < lines.count {
                let candidate = here.dashIndented
                    ? lines[index].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                    : lines[index]
                if candidate == here.delimiter { index += 1; break }
                body.append(lines[index])
                index += 1
            }
            bodies.append(body.joined(separator: "\n"))
        }
        return (kept.joined(separator: "\n"), bodies)
    }

    /// A heredoc operator found on a line: its delimiter, whether it's the `<<-` indented
    /// form, and the line with the `<<…DELIM` operator removed.
    private struct Heredoc {
        let delimiter: String
        let dashIndented: Bool
        let lineWithoutOperator: String
    }

    /// Detects a heredoc redirection (`<<EOF`, `<<-'EOF'`, …) in a line and extracts its
    /// delimiter, or nil when the line opens no heredoc.
    ///
    /// Scans for the operator rather than regex-matching it anywhere in the line, because two
    /// things that merely *look* like `<<DELIM` must not open a heredoc: a `<<<'WORD'`
    /// herestring (which carries its input in the word itself and has no body), and a `<<` that
    /// sits inside a quoted string (`grep -n "a << EOF b"`). Treating either as a heredoc
    /// swallows every following line up to a delimiter that never comes, so the rest of the
    /// pipeline — including any `rm` — disappears from the summary.
    private static func heredocStart(in line: String) -> Heredoc? {
        let chars = Array(line)
        var quote: Character? = nil
        // The quoting context saved at each open `$(`, restored at its `)`.
        var substitutions: [Character?] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                // Inside double quotes a backslash still escapes; inside single quotes nothing does.
                if c == "\\", q == "\"" { i += 2; continue }
                // `$(` opens a command substitution even inside double quotes, and shell syntax
                // resumes within it — which is how `git commit -m "$(cat <<'EOF' … EOF)"`, the
                // form agents actually emit, opens a heredoc from inside a quoted argument.
                if q == "\"", c == "$", i + 1 < chars.count, chars[i + 1] == "(" {
                    substitutions.append(quote)
                    quote = nil
                    i += 2
                    continue
                }
                if c == q { quote = nil }
                i += 1
                continue
            }
            switch c {
            case "$" where i + 1 < chars.count && chars[i + 1] == "(":
                substitutions.append(nil)
                i += 2
            case ")" where !substitutions.isEmpty:
                quote = substitutions.removeLast()
                i += 1
            case "'", "\"":
                quote = c
                i += 1
            case "\\":
                i += 2  // an escaped character is literal text, never an operator
            case "<" where i + 1 < chars.count && chars[i + 1] == "<":
                // `<<<word` is a herestring: its input *is* the word, so there is no body to
                // consume and no delimiter to look for.
                if i + 2 < chars.count, chars[i + 2] == "<" { i += 3; continue }
                if let here = heredocOperator(chars, at: i) { return here }
                i += 2
            default:
                i += 1
            }
        }
        return nil
    }

    /// Parses a `<<`/`<<-` operator that starts at `start` (the first `<`), returning the
    /// heredoc it opens — or nil when what follows isn't a delimiter word, in which case the
    /// `<<` is some other redirection and the line opens no heredoc.
    private static func heredocOperator(_ chars: [Character], at start: Int) -> Heredoc? {
        var j = start + 2
        let dashIndented = j < chars.count && chars[j] == "-"
        if dashIndented { j += 1 }
        while j < chars.count, chars[j] == " " || chars[j] == "\t" { j += 1 }
        var quote: Character? = nil
        if j < chars.count, chars[j] == "'" || chars[j] == "\"" {
            quote = chars[j]
            j += 1
        }
        let wordStart = j
        while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" { j += 1 }
        // A delimiter is a word, so it can't start with a digit — `cmd << 2` is a redirection.
        guard j > wordStart, !chars[wordStart].isNumber else { return nil }
        let delimiter = String(chars[wordStart..<j])
        if let quote {
            guard j < chars.count, chars[j] == quote else { return nil }
            j += 1
        }
        let without = String(chars[..<start]) + " " + String(chars[j...])
        return Heredoc(delimiter: delimiter, dashIndented: dashIndented, lineWithoutOperator: without)
    }

    /// Splits a (heredoc-stripped) command into individual command segments on the shell
    /// separators that chain commands — `&&`, `||`, `;`, `|`, and newlines — so each
    /// invocation in a pipeline is parsed on its own. Separators inside quotes, or escaped with
    /// a backslash, are left alone; a trailing `\` continues the line rather than ending it.
    /// Backslashes are passed through to ``tokenize(_:)``, which resolves them.
    public static func splitSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var quote: Character? = nil
        let chars = Array(command)
        var i = 0
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { segments.append(trimmed) }
            current = ""
        }
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                // A backslash escapes inside double quotes only — single quotes are literal.
                if c == "\\", q == "\"", i + 1 < chars.count {
                    current.append(c); current.append(chars[i + 1]); i += 2
                    continue
                }
                current.append(c)
                if c == q { quote = nil }
                i += 1
                continue
            }
            switch c {
            case "'", "\"":
                quote = c; current.append(c); i += 1
            case "\\" where i + 1 < chars.count:
                // `foo \<newline> bar` is one command continued across lines; any other escaped
                // character (`\;`, `\&`, `\ `) is literal text, not a separator.
                if chars[i + 1] == "\n" { i += 2 } else { current.append(c); current.append(chars[i + 1]); i += 2 }
            case "\n", ";":
                flush(); i += 1
            case "&" where i + 1 < chars.count && chars[i + 1] == "&":
                flush(); i += 2
            case "|" where i + 1 < chars.count && chars[i + 1] == "|":
                flush(); i += 2
            case "|":
                flush(); i += 1
            default:
                current.append(c); i += 1
            }
        }
        flush()
        return segments
    }

    /// Splits one command segment into tokens, honoring single and double quotes (the quotes
    /// themselves are dropped) and backslash escapes (`git commit -m Fix\ the\ crash` is one
    /// message, not three tokens). Enough shell-awareness to read a subcommand, flags, and a
    /// quoted commit message without a full parser.
    public static func tokenize(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character? = nil
        var sawChar = false
        let chars = Array(segment)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                // Inside double quotes a backslash escapes only the few characters that are
                // special there; `"C:\path"` keeps its backslash, as bash does. Single quotes
                // take everything literally.
                if c == "\\", q == "\"", i + 1 < chars.count,
                   #"$`"\"#.contains(chars[i + 1]) || chars[i + 1] == "\n" {
                    current.append(chars[i + 1]); i += 2
                    continue
                }
                if c == q { quote = nil } else { current.append(c) }
                i += 1
                continue
            }
            switch c {
            case "'", "\"":
                quote = c; sawChar = true; i += 1
            case "\\" where i + 1 < chars.count:
                // Unquoted, a backslash escapes whatever follows — including the space that
                // would otherwise end the token.
                current.append(chars[i + 1]); sawChar = true; i += 2
            case " ", "\t":
                if sawChar { tokens.append(current); current = ""; sawChar = false }
                i += 1
            default:
                current.append(c); sawChar = true; i += 1
            }
        }
        if sawChar { tokens.append(current) }
        return tokens
    }

    // MARK: - Expansions

    /// Whether a value is *entirely* one command substitution — `$(…)` or a backtick pair —
    /// with nothing but whitespace around it.
    ///
    /// Such a value carries no text of its own. The words the user actually wrote live in the
    /// substitution's input, which for the commit form agents emit —
    /// `git commit -m "$(cat <<'EOF' … EOF)"` — is the heredoc ``stripHeredocs(_:)`` already
    /// pulled aside. A caller that wants to *display* the value must look there instead, or it
    /// renders the shell fragment `$(cat` as if it were the message.
    ///
    /// Text with a substitution merely embedded in it (`"Release $(cat VERSION)"`) is not
    /// wholly a substitution — its literal part is still worth showing — so this returns false.
    public static func isWhollyCommandSubstitution(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, trimmed.hasPrefix("`"), trimmed.hasSuffix("`") { return true }
        guard trimmed.hasPrefix("$("), trimmed.hasSuffix(")") else { return false }
        // The closing paren must be the one that opened it — `$(a) $(b)` is two substitutions
        // with text between them, not one value.
        let chars = Array(trimmed)
        var depth = 0
        for (index, c) in chars.enumerated() {
            if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
            if depth == 0, c == ")" { return index == chars.count - 1 }
        }
        return false
    }

    // MARK: - Shell control flow

    /// The shell keywords that merely *introduce* a command body — `do`/`then`/`else` and the
    /// `{` group opener. They prefix the command that actually runs, so dropping them lets that
    /// command parse on its own: `then cat x` reads as `cat x`, `do rm -rf y` as `rm -rf y`.
    public static let bodyIntroducerKeywords: Set<String> = ["do", "then", "else", "{"]

    /// The pure structural keywords that carry no operation of their own — a loop/conditional
    /// terminator (`done`/`fi`/`esac`/`}`), the `for … in` connective, and the loop-control
    /// words `break`/`continue`. Skipped like `cd`, so they never render as a bogus program step.
    public static let structuralKeywords: Set<String> = ["done", "fi", "esac", "}", "in", "break", "continue"]

    /// The keywords that open a *loop* header — `for`/`while`/`until`/`select`.
    public static let loopKeywords: Set<String> = ["for", "while", "until", "select"]

    /// The keywords that open a *conditional* header — `if`/`elif`/`case`.
    public static let conditionalKeywords: Set<String> = ["if", "elif", "case"]

    /// Drops any leading body-introducer keywords (`do`/`then`/`else`/`{`) from a tokenized
    /// segment, so the command they precede lands at the front. `then rm -rf x` → `rm -rf x`;
    /// a bare `do`/`then`/`else` peels to nothing (an empty result the caller skips).
    public static func stripBodyIntroducers(_ tokens: [String]) -> [String] {
        var rest = tokens[...]
        while let first = rest.first, bodyIntroducerKeywords.contains(first) {
            rest = rest.dropFirst()
        }
        return Array(rest)
    }

    /// Drops a leading `sudo` and any `VAR=value` environment assignments from a tokenized
    /// segment, so the real command (`git`, `rm`, …) lands at the front. `sudo foo=1 git …`
    /// → `git …`.
    public static func stripLeadingPrefixes(_ tokens: [String]) -> [String] {
        var rest = tokens[...]
        while let first = rest.first, first == "sudo" || isEnvAssignment(first) {
            rest = rest.dropFirst()
        }
        return Array(rest)
    }

    /// Whether a token is a `NAME=value` shell environment assignment (so it can be skipped
    /// when looking for the command word).
    public static func isEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { return false }
        return token[..<eq].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// The value of a flag given either as `--flag value` / `-f value` or `--flag=value`.
    public static func flagValue(_ args: [String], short: String, long: String) -> String? {
        for (i, a) in args.enumerated() {
            if a == short || a == long, i + 1 < args.count { return args[i + 1] }
            for prefix in ["\(long)=", "\(short)="] where a.hasPrefix(prefix) {
                return String(a.dropFirst(prefix.count))
            }
        }
        return nil
    }

    /// The positional operands of a command: tokens that aren't flags and aren't the value
    /// consumed by a value-taking flag (`valueFlags`). A bare `--` ends option parsing, so
    /// everything after it counts as a positional even when it starts with `-`. Good enough to
    /// recover a branch, remote, or path operand.
    public static func positionals(_ args: [String], valueFlags: Set<String>) -> [String] {
        var out: [String] = []
        var skipNext = false
        var endOfOptions = false
        for a in args {
            if skipNext { skipNext = false; continue }
            if endOfOptions { out.append(a); continue }
            if a == "--" { endOfOptions = true; continue }
            if a.hasPrefix("-") {
                if valueFlags.contains(a) { skipNext = true }
                continue
            }
            out.append(a)
        }
        return out
    }
}

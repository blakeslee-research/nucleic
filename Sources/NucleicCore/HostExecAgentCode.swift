import Foundation

/// Finds the code a `host_exec` command would *execute* — as opposed to the established tools it
/// runs — so ``HostExecPolicy`` can apply one rule to it: **code the agent wrote does not run on
/// the user's real Mac**, whatever the language, interpreter, compile step, wrapper or path.
///
/// The rule used to be a list of refused program names (`python3`, `node`, …). That made it read
/// as a rule about *languages*, and an agent refused `python3` rewrote the same probe in Swift and
/// ran it with `swift probe.swift`, because `swift` was on the trusted build list. This type looks
/// at what each command does instead:
///
///   - ``Finding/Kind/inline`` — program text on the command line or fed on stdin (`python3 -c`,
///     `swift -`, `perl -e`, `osascript -e`, a heredoc or pipe into an interpreter or shell). Always
///     agent-written; there is no file to check.
///   - ``Finding/Kind/script`` — a file an interpreter runs (`swift x.swift`, `bash x.sh`, `source x`).
///   - ``Finding/Kind/binary`` — a file run as a program (`./probe`, `/tmp/x`, `.build/debug/X`, a
///     library injected with `DYLD_INSERT_LIBRARIES`, an `.app` or `.command` handed to `open`).
///   - ``Finding/Kind/buildRecipe`` — a Makefile or justfile whose recipes `make`/`just` runs.
///   - ``Finding/Kind/unverifiable`` — the program is computed when the command runs (`$P`, `$(…)`,
///     `xargs swift`), so nothing static can say what it is. Fails closed.
///
/// Whether a script, binary or recipe file was written by the agent is decided afterwards from the
/// file itself (``HostExecProvenance``); this type only finds the candidates, from the text alone.
///
/// Project build and test commands — `swift build`, `swift test`, `swift run <target>`,
/// `xcodebuild`, `make <target>` over a tracked Makefile — are not findings. That is the stated
/// limit of a text-and-file check: code compiled *by the project's own build* is project work.
public enum HostExecAgentCode {
    public struct Finding: Equatable, Hashable, Sendable {
        public enum Kind: String, Equatable, Hashable, Sendable {
            case inline
            case script
            case binary
            case buildRecipe
            case unverifiable
        }

        public let kind: Kind
        /// The interpreter or launcher (`swift`, `python3`, `sh`, `make`, `open`), or the program
        /// itself for a ``Kind/binary``.
        public let program: String
        /// The file, as written in the command (unresolved), for script/binary/buildRecipe.
        public let path: String?
        /// Other file names to try when ``path`` is a default (`Makefile` → `makefile`, `GNUmakefile`).
        public let alternatives: [String]
        /// The directory the command had `cd`'d into when this ran, as written (nil: the workdir).
        public let directory: String?
        /// The same command compiled, copied, downloaded or redirected output to this path, so it
        /// is the agent's whatever the file looks like before the command runs.
        public let producedInCommand: Bool
        /// `swift <word>`: a missing file means `<word>` is a `swift-<word>` subcommand, not code.
        public let missingMeansSubcommand: Bool
        /// Why a ``Kind/unverifiable`` finding couldn't be pinned down.
        public let note: String?

        public init(
            kind: Kind, program: String, path: String? = nil, alternatives: [String] = [],
            directory: String? = nil, producedInCommand: Bool = false,
            missingMeansSubcommand: Bool = false, note: String? = nil
        ) {
            self.kind = kind
            self.program = program
            self.path = path
            self.alternatives = alternatives
            self.directory = directory
            self.producedInCommand = producedInCommand
            self.missingMeansSubcommand = missingMeansSubcommand
            self.note = note
        }

        /// How the finding reads in a refusal or on the approval card.
        public var display: String {
            switch kind {
            case .inline:
                return "inline \(program) code"
            case .script:
                return "`\(path ?? "?")` (run by \(program))"
            case .binary:
                return "`\(path ?? program)`"
            case .buildRecipe:
                return "the \(program) recipes in `\(path ?? "?")`"
            case .unverifiable:
                return "a program chosen when the command runs (\(note ?? program))"
            }
        }
    }

    /// Every piece of code `command` would execute that isn't an established tool. Empty when the
    /// command only runs installed programs (builds, tests, inspection).
    public static func findings(in command: String) -> [Finding] {
        var walker = Walker()
        walker.walk(command, depth: 0)
        var seen = Set<Finding>()
        return walker.findings.filter { seen.insert($0).inserted }
    }

    // MARK: - Program tables

    /// Interpreter families: every program that runs source code it's given.
    enum Family: Equatable {
        case shell, python, node, ruby, perl, php, lua, rscript, tcl, expect, osascript, awk,
            swift, swiftFrontend, deno, bun, goTool, java, jshell, groovy, kotlin, uv, tcc,
            automator
    }

    static func family(of name: String) -> Family? {
        switch name {
        case "sh", "bash", "zsh", "dash", "ksh", "mksh", "ash", "fish", "csh", "tcsh", "rbash":
            return .shell
        case "node", "nodejs": return .node
        case "osascript": return .osascript
        case "awk", "gawk", "mawk", "nawk": return .awk
        case "swift": return .swift
        case "swift-frontend": return .swiftFrontend
        case "deno": return .deno
        case "bun": return .bun
        case "go": return .goTool
        case "java": return .java
        case "jshell": return .jshell
        case "groovy": return .groovy
        case "kotlin", "kotlinc": return .kotlin
        case "uv": return .uv
        case "tcc": return .tcc
        case "expect": return .expect
        case "automator": return .automator
        case "rscript", "r": return .rscript
        default: break
        }
        // Versioned names: python3.12, pypy3, ruby3.3, perl5.34, php8.3, lua5.4, tclsh8.6.
        let stem = name.trimmingCharacters(in: CharacterSet(charactersIn: "0123456789."))
        switch stem {
        case "python", "pypy": return .python
        case "ruby": return .ruby
        case "perl": return .perl
        case "php": return .php
        case "lua", "luajit": return .lua
        case "tclsh", "wish": return .tcl
        default: return nil
        }
    }

    /// Compilers whose output the same command may then run (`swiftc p.swift -o p && ./p`).
    static let compilers: Set<String> = [
        "swiftc", "clang", "clang++", "gcc", "g++", "cc", "c++", "rustc",
    ]

    /// Flags that only print information — an interpreter given nothing but these runs no code.
    static let infoFlags: Set<String> = [
        "--version", "-version", "-V", "--help", "-help", "-h", "-?",
    ]

    /// `swift` subcommands: project work, not a script operand.
    static let swiftSubcommands: Set<String> = [
        "build", "test", "run", "package", "sdk", "format", "help", "symbolgraph-extract",
        "api-digester", "api-extract", "demangle", "frontend", "driver", "autolink-extract",
        "migrate", "experimental-sdk", "package-registry", "package-collection", "plugin",
    ]

    /// Environment variables that load code into whatever program they prefix.
    static let injectedLibraryVariables: Set<String> = ["DYLD_INSERT_LIBRARIES", "LD_PRELOAD"]
    static let injectedScriptVariables: Set<String> = ["BASH_ENV", "ENV"]

    /// File types `open` launches as programs rather than documents.
    static let launchableExtensions: Set<String> = [
        "app", "command", "tool", "sh", "workflow", "scpt", "applescript", "terminal", "action",
    ]

    /// Stands in for a `$(…)`, backtick or process substitution after its body has been walked.
    static let placeholder = "__nucleic_dynamic__"

    // MARK: - Walker

    struct Walker {
        var findings: [Finding] = []
        /// The `cd` in effect, as written; nil means the workdir.
        var directory: String?
        /// Paths this command writes (compiler output, redirections, copies, downloads), normalized.
        var produced: Set<String> = []

        static let maxDepth = 6

        mutating func walk(_ command: String, depth: Int) {
            guard depth <= Self.maxDepth else {
                add(Finding(kind: .unverifiable, program: "sh", note: "nesting too deep to read"))
                return
            }
            let (flattened, _) = ShellLexer.stripHeredocs(command)
            let (text, inner) = HostExecAgentCode.extractSubstitutions(flattened)
            for body in inner { walk(body, depth: depth + 1) }
            let segments = ShellLexer.splitSegments(text)
            // Writes first, so `cat > x.sh …; sh x.sh` knows x.sh is produced here wherever it sits.
            // The `cd`s are followed so each write is recorded where it lands, then rewound.
            let start = directory
            for segment in segments {
                let tokens = HostExecAgentCode.cleaned(ShellLexer.tokenize(segment))
                if let head = tokens.first, ["cd", "pushd"].contains(HostExecAgentCode.basename(head)) {
                    directory = HostExecAgentCode.join(
                        directory, tokens.dropFirst().first { !$0.hasPrefix("-") } ?? "~")
                    continue
                }
                notePaths(written: tokens)
            }
            directory = start
            for segment in segments {
                let tokens = HostExecAgentCode.cleaned(ShellLexer.tokenize(segment))
                runCommand(tokens, depth: depth, argsFromStdin: false)
            }
        }

        mutating func add(_ finding: Finding) { findings.append(finding) }

        func isProduced(_ path: String) -> Bool {
            produced.contains(HostExecAgentCode.normalize(path, directory: directory))
        }

        // MARK: Paths the command writes

        mutating func notePaths(written tokens: [String]) {
            var i = 0
            while i < tokens.count {
                let t = tokens[i]
                if let redirect = HostExecAgentCode.redirection(t), redirect.writes {
                    let target = redirect.target.isEmpty && i + 1 < tokens.count ? tokens[i + 1] : redirect.target
                    // `2>&1` / `>&-` duplicate a descriptor; they write no file.
                    let duplicatesDescriptor = redirect.op.contains("&") && redirect.op != "&>" && redirect.op != "&>>"
                    if !target.isEmpty, !duplicatesDescriptor, target != "/dev/null" { markProduced(target) }
                    if redirect.target.isEmpty { i += 1 }
                }
                i += 1
            }
            let args = HostExecAgentCode.splitRedirections(tokens).args
            // A compiler anywhere in the words (`xcrun swiftc …`, `sudo clang …`) writes its output.
            if let at = args.firstIndex(where: { HostExecAgentCode.compilers.contains(HostExecAgentCode.basename($0).lowercased()) }) {
                let name = HostExecAgentCode.basename(args[at]).lowercased()
                for output in HostExecAgentCode.compilerOutputs(name: name, args: Array(args[(at + 1)...])) {
                    markProduced(output)
                }
                return
            }
            let resolved = HostExecAgentCode.stripPrefixWords(args)
            guard let head = resolved.first else { return }
            let name = HostExecAgentCode.basename(head).lowercased()
            let rest = Array(resolved.dropFirst())
            switch name {
            case "tee":
                for a in rest where !a.hasPrefix("-") { markProduced(a) }
            case "cp", "mv", "ln", "install", "ditto", "rsync", "scp":
                let operands = rest.filter { !$0.hasPrefix("-") }
                if operands.count >= 2, let dest = operands.last { markProduced(dest) }
            case "curl":
                if let out = ShellLexer.flagValue(rest, short: "-o", long: "--output") { markProduced(out) }
            case "wget":
                if let out = ShellLexer.flagValue(rest, short: "-O", long: "--output-document") {
                    markProduced(out)
                }
            default:
                break
            }
        }

        mutating func markProduced(_ path: String) {
            produced.insert(HostExecAgentCode.normalize(path, directory: directory))
        }

        // MARK: One command

        mutating func runCommand(_ input: [String], depth: Int, argsFromStdin: Bool) {
            let (args0, stdinFed) = HostExecAgentCode.splitRedirections(input)
            var tokens = args0
            var fromStdin = argsFromStdin
            var guardCount = 0
            while let head = tokens.first, guardCount < 32 {
                guardCount += 1
                // Leading `NAME=value` assignments, which may inject code into the program.
                if ShellLexer.isEnvAssignment(head) {
                    noteEnvironmentAssignment(head)
                    tokens.removeFirst()
                    continue
                }
                if head.contains(HostExecAgentCode.placeholder)
                    || (head.hasPrefix("$") && !head.contains("/"))
                {
                    add(Finding(
                        kind: .unverifiable, program: head, directory: directory,
                        note: "`\(head)` is computed when the command runs"))
                    return
                }
                let name = HostExecAgentCode.basename(head).lowercased()
                // Keywords that put a command after them.
                if ["if", "elif", "while", "until", "!", "then", "do", "else", "{", "time"].contains(name) {
                    tokens.removeFirst()
                    continue
                }
                if ["for", "select", "case", "function"].contains(name)
                    || ShellLexer.structuralKeywords.contains(name)
                {
                    return
                }
                if name == "cd" || name == "pushd" {
                    let target = tokens.dropFirst().first { !$0.hasPrefix("-") } ?? "~"
                    directory = HostExecAgentCode.join(directory, target)
                    return
                }
                if name == "export" {
                    for assignment in tokens.dropFirst() where ShellLexer.isEnvAssignment(assignment) {
                        noteEnvironmentAssignment(assignment)
                    }
                    return
                }
                // A program named by path is itself a file that may be the agent's — checked before
                // unwrapping, so a planted `./env` or `/tmp/sudo` is seen as the file it is.
                if head.contains("/") || head.hasPrefix("~") {
                    add(Finding(
                        kind: .binary, program: name, path: head, directory: directory,
                        producedInCommand: isProduced(head)))
                }
                if let unwrapped = unwrap(name: name, args: Array(tokens.dropFirst()), fromStdin: &fromStdin) {
                    switch unwrapped {
                    case .command(let next):
                        tokens = next
                        continue
                    case .noCommand:
                        return
                    }
                }
                dispatch(
                    programToken: head, name: name, args: Array(tokens.dropFirst()),
                    stdinFed: stdinFed, argsFromStdin: fromStdin, depth: depth)
                return
            }
        }

        mutating func noteEnvironmentAssignment(_ assignment: String) {
            guard let eq = assignment.firstIndex(of: "=") else { return }
            let name = String(assignment[..<eq])
            let value = String(assignment[assignment.index(after: eq)...])
            guard !value.isEmpty else { return }
            if HostExecAgentCode.injectedLibraryVariables.contains(name) {
                for path in value.split(separator: ":") where !path.isEmpty {
                    add(Finding(
                        kind: .binary, program: name, path: String(path), directory: directory,
                        producedInCommand: isProduced(String(path))))
                }
            } else if HostExecAgentCode.injectedScriptVariables.contains(name) {
                add(Finding(
                    kind: .script, program: "sh (\(name))", path: value, directory: directory,
                    producedInCommand: isProduced(value)))
            }
        }

        enum Unwrapped { case command([String]), noCommand }

        /// A wrapper runs the command in its operands (`env`, `sudo`, `xcrun`, `timeout`, `xargs`, …).
        /// Returns the wrapped command, `.noCommand` when the wrapper runs nothing here
        /// (`command -v x`, `xcrun --find swift`), or nil when `name` isn't a wrapper.
        mutating func unwrap(name: String, args: [String], fromStdin: inout Bool) -> Unwrapped? {
            func skipOptions(
                _ args: [String], valueFlags: Set<String>, positionals: Int = 0
            ) -> [String] {
                var i = 0
                var remaining = positionals
                while i < args.count {
                    let a = args[i]
                    if a == "--" { return Array(args[(i + 1)...]) }
                    if ShellLexer.isEnvAssignment(a) { noteEnvironmentAssignment(a); i += 1; continue }
                    if a.hasPrefix("-"), a.count > 1 {
                        i += valueFlags.contains(a) ? 2 : 1
                        continue
                    }
                    if remaining > 0 { remaining -= 1; i += 1; continue }
                    break
                }
                return i < args.count ? Array(args[i...]) : []
            }
            func wrapped(_ rest: [String]) -> Unwrapped { rest.isEmpty ? .noCommand : .command(rest) }

            switch name {
            case "sudo":
                return wrapped(skipOptions(args, valueFlags: ["-u", "-g", "-h", "-p", "-C", "-U", "-r", "-t", "-D", "-R", "-T"]))
            case "doas":
                return wrapped(skipOptions(args, valueFlags: ["-u", "-C"]))
            case "env":
                // `env -S "python3 -c …"` splits its string into the command.
                if let split = ShellLexer.flagValue(args, short: "-S", long: "--split-string") {
                    let after = args.drop { $0 != "-S" && $0 != "--split-string" && !$0.hasPrefix("--split-string=") }
                    let tail = Array(after.dropFirst(after.first?.contains("=") == true ? 1 : 2))
                    return wrapped(HostExecAgentCode.cleaned(ShellLexer.tokenize(split)) + tail)
                }
                return wrapped(skipOptions(args, valueFlags: ["-u", "--unset", "-C", "--chdir", "-P"]))
            case "command":
                if args.contains(where: { $0 == "-v" || $0 == "-V" }) { return .noCommand }
                return wrapped(skipOptions(args, valueFlags: []))
            case "builtin", "nohup", "unbuffer", "chronic", "setsid", "exec":
                return wrapped(skipOptions(args, valueFlags: ["-a"]))
            case "nice":
                return wrapped(skipOptions(args, valueFlags: ["-n", "--adjustment"]))
            case "ionice":
                return wrapped(skipOptions(args, valueFlags: ["-c", "-n", "-p"]))
            case "timeout", "gtimeout":
                return wrapped(skipOptions(args, valueFlags: ["-s", "--signal", "-k", "--kill-after"], positionals: 1))
            case "flock":
                return wrapped(skipOptions(args, valueFlags: ["-w", "-E"], positionals: 1))
            case "stdbuf":
                return wrapped(skipOptions(args, valueFlags: ["-i", "-o", "-e"]))
            case "caffeinate":
                return wrapped(skipOptions(args, valueFlags: ["-t", "-w"]))
            case "arch":
                return wrapped(skipOptions(args, valueFlags: ["-e"]))
            case "sandbox-exec":
                return wrapped(skipOptions(args, valueFlags: ["-f", "-n", "-p", "-D"]))
            case "taskpolicy":
                return wrapped(skipOptions(args, valueFlags: ["-c", "-d", "-g", "-t", "-l", "-p"]))
            case "watch":
                return wrapped(skipOptions(args, valueFlags: ["-n", "--interval", "-d"]))
            case "script":
                return wrapped(skipOptions(args, valueFlags: ["-F", "-t", "-T"], positionals: 1))
            case "xargs", "parallel":
                fromStdin = true
                let rest = skipOptions(
                    args, valueFlags: ["-I", "-J", "-L", "-n", "-P", "-s", "-E", "-d", "-a", "-R", "-S", "-j"])
                return wrapped(rest)
            case "xcrun":
                if args.contains(where: { ["-f", "--find", "--show-sdk-path", "--show-sdk-version",
                                           "--show-sdk-build-version", "--show-sdk-platform-path",
                                           "--show-sdk-platform-version", "--show-toolchain-path"].contains($0) })
                {
                    return .noCommand
                }
                return wrapped(skipOptions(args, valueFlags: ["--sdk", "-sdk", "--toolchain", "-toolchain"]))
            case "launchctl":
                if let first = args.first, first == "submit", let dash = args.firstIndex(of: "--") {
                    return wrapped(Array(args[(dash + 1)...]))
                }
                if let first = args.first, first == "asuser", args.count > 2 {
                    return wrapped(Array(args.dropFirst(2)))
                }
                return .noCommand
            case "uv":
                guard args.first == "run" else { return .noCommand }
                let rest = skipOptions(
                    Array(args.dropFirst()),
                    valueFlags: ["--with", "--python", "-p", "--project", "--directory", "--env-file", "--package"])
                guard let first = rest.first else { return .noCommand }
                if first.hasSuffix(".py") || first.contains("/") {
                    add(Finding(
                        kind: .script, program: "uv run", path: first, directory: directory,
                        producedInCommand: isProduced(first)))
                    return .noCommand
                }
                return .command(rest)
            default:
                return nil
            }
        }

        // MARK: Programs

        mutating func dispatch(
            programToken: String, name: String, args: [String], stdinFed: Bool,
            argsFromStdin: Bool, depth: Int
        ) {
            switch name {
            case "eval":
                let body = args.joined(separator: " ")
                if body.contains("$") || body.contains("`") || body.contains(HostExecAgentCode.placeholder) {
                    add(Finding(kind: .unverifiable, program: "eval", directory: directory,
                                note: "`eval` of text built when the command runs"))
                } else {
                    walk(body, depth: depth + 1)
                }
                return
            case "source", ".":
                if let path = args.first {
                    script(path, program: name)
                }
                return
            case "find":
                runFindExec(args, depth: depth)
                return
            case "make", "gmake", "just":
                buildRecipe(name: name, args: args)
                return
            case "open":
                runOpen(args)
                return
            default:
                break
            }

            if HostExecAgentCode.compilers.contains(name) {
                // Compiling runs nothing; running the output is caught where it runs.
                return
            }

            guard let family = HostExecAgentCode.family(of: name) else { return }
            if argsFromStdin {
                add(Finding(kind: .unverifiable, program: name, directory: directory,
                            note: "`\(name)` is given its files on stdin"))
                return
            }
            interpreter(family, name: name, args: args, stdinFed: stdinFed, depth: depth)
        }

        mutating func script(_ path: String, program: String, missingMeansSubcommand: Bool = false) {
            if path.contains(HostExecAgentCode.placeholder) {
                add(Finding(kind: .unverifiable, program: program, directory: directory,
                            note: "`\(program)` runs a file named when the command runs"))
                return
            }
            add(Finding(
                kind: .script, program: program, path: path, directory: directory,
                producedInCommand: isProduced(path), missingMeansSubcommand: missingMeansSubcommand))
        }

        mutating func inline(_ program: String) {
            add(Finding(kind: .inline, program: program, directory: directory))
        }

        /// The generic interpreter shape: inline-code flags, value-taking flags, then a script
        /// operand; nothing at all means the program reads its code from stdin.
        mutating func generic(
            name: String, args: [String], stdinFed: Bool, inlineFlags: Set<String>,
            valueFlags: Set<String>, scriptFlags: Set<String> = [], moduleFlags: Set<String> = [],
            clusterInlineLetters: Set<Character> = []
        ) {
            var i = 0
            while i < args.count {
                let a = args[i]
                if a == "--" {
                    if i + 1 < args.count { script(args[i + 1], program: name) } else { inline(name) }
                    return
                }
                if inlineFlags.contains(a) || inlineFlags.contains(where: { $0.hasPrefix("--") && a.hasPrefix($0 + "=") }) {
                    inline(name)
                    return
                }
                // Clustered single-letter flags: `perl -ne '…'`, `python3 -Bc '…'`.
                if !clusterInlineLetters.isEmpty, a.hasPrefix("-"), !a.hasPrefix("--"), a.count > 2,
                   a.dropFirst().allSatisfy(\.isLetter),
                   a.dropFirst().contains(where: clusterInlineLetters.contains)
                {
                    inline(name)
                    return
                }
                if scriptFlags.contains(a) {
                    if i + 1 < args.count { script(args[i + 1], program: name) }
                    return
                }
                if moduleFlags.contains(a) { return }
                if a == "-" { inline(name); return }
                if a.hasPrefix("-") || a.hasPrefix("+") {
                    i += valueFlags.contains(a) ? 2 : 1
                    continue
                }
                script(a, program: name)
                return
            }
            if !stdinFed, args.contains(where: HostExecAgentCode.infoFlags.contains) { return }
            inline(name)
        }

        mutating func interpreter(_ family: Family, name: String, args: [String], stdinFed: Bool, depth: Int) {
            switch family {
            case .shell:
                shell(name: name, args: args, stdinFed: stdinFed, depth: depth)
            case .python:
                // `-m module` runs an installed module; the container-runnable refusal covers it.
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-c"],
                        valueFlags: ["-W", "-X", "-Q"], moduleFlags: ["-m"], clusterInlineLetters: ["c"])
            case .node:
                generic(name: name, args: args, stdinFed: stdinFed,
                        inlineFlags: ["-e", "--eval", "-p", "--print"],
                        valueFlags: ["-r", "--require", "--import", "--loader", "--experimental-loader",
                                     "--input-type", "-C", "--conditions", "--env-file"])
            case .ruby:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-e"],
                        valueFlags: ["-I", "-r", "-C", "-E", "-F"], clusterInlineLetters: ["e"])
            case .perl:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-e", "-E"],
                        valueFlags: ["-I", "-m", "-M"], clusterInlineLetters: ["e", "E"])
            case .php:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-r", "-B", "-R", "-E"],
                        valueFlags: ["-c", "-d", "-t", "-z", "-S"], scriptFlags: ["-f"])
            case .lua:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-e"], valueFlags: ["-l"])
            case .rscript:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-e"],
                        valueFlags: [], scriptFlags: ["-f", "--file"])
            case .tcl, .automator, .jshell:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: [], valueFlags: [])
            case .expect:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-c"],
                        valueFlags: [], scriptFlags: ["-f"])
            case .groovy:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-e"],
                        valueFlags: ["-cp", "-classpath", "--classpath"])
            case .osascript:
                generic(name: name, args: args, stdinFed: stdinFed, inlineFlags: ["-e"],
                        valueFlags: ["-l", "-s"])
            case .awk:
                awk(name: name, args: args)
            case .swift:
                swift(args: args, stdinFed: stdinFed)
            case .swiftFrontend:
                if args.contains("-interpret") {
                    if let source = args.first(where: { $0.hasSuffix(".swift") }) {
                        script(source, program: name)
                    } else {
                        inline(name)
                    }
                }
            case .kotlin:
                if let i = args.firstIndex(of: "-script"), i + 1 < args.count {
                    script(args[i + 1], program: name)
                } else if let source = args.first(where: { $0.hasSuffix(".kts") }) {
                    script(source, program: name)
                } else if args.contains("-e") {
                    inline(name)
                }
            case .deno:
                guard let sub = args.first else { inline(name); return }
                let rest = Array(args.dropFirst())
                switch sub {
                case "eval", "repl": inline(name)
                case "run":
                    generic(name: name, args: rest, stdinFed: stdinFed, inlineFlags: [],
                            valueFlags: ["--config", "-c", "--import-map", "--location", "--env-file"])
                default:
                    if HostExecAgentCode.looksLikeSourceFile(sub) { script(sub, program: name) }
                }
            case .bun:
                guard let sub = args.first else { inline(name); return }
                if ["-e", "--eval", "-p", "--print", "repl"].contains(sub) { inline(name); return }
                let target = sub == "run" ? args.dropFirst().first(where: { !$0.hasPrefix("-") }) : sub
                if let target, HostExecAgentCode.looksLikeSourceFile(target) { script(target, program: name) }
            case .goTool:
                guard args.first == "run" else { return }
                if let source = args.dropFirst().first(where: { !$0.hasPrefix("-") }) {
                    script(source, program: "go run")
                }
            case .java:
                var i = 0
                while i < args.count {
                    let a = args[i]
                    if a == "-jar", i + 1 < args.count {
                        add(Finding(kind: .binary, program: "java -jar", path: args[i + 1], directory: directory,
                                    producedInCommand: isProduced(args[i + 1])))
                        return
                    }
                    if ["-cp", "-classpath", "--class-path", "-p", "--module-path", "-m", "--module"].contains(a) {
                        i += 2
                        continue
                    }
                    if a.hasPrefix("-") { i += 1; continue }
                    if a.hasSuffix(".java") {
                        script(a, program: name)
                    } else {
                        add(Finding(kind: .unverifiable, program: name, directory: directory,
                                    note: "`java \(a)` loads a class from the class path"))
                    }
                    return
                }
            case .uv:
                return
            case .tcc:
                if let i = args.firstIndex(of: "-run") {
                    if let source = args[(i + 1)...].first(where: { !$0.hasPrefix("-") }) {
                        script(source, program: name)
                    } else {
                        inline(name)
                    }
                }
            }
        }

        mutating func shell(name: String, args: [String], stdinFed: Bool, depth: Int) {
            var i = 0
            var commandString = false
            while i < args.count {
                let a = args[i]
                if a == "--" { i += 1; break }
                if a.hasPrefix("--") {
                    i += ["--rcfile", "--init-file"].contains(a) ? 2 : 1
                    continue
                }
                if a.count > 1, a.hasPrefix("-") || a.hasPrefix("+") {
                    let letters = a.dropFirst()
                    if ["o", "O"].contains(String(letters)) { i += 2; continue }
                    if a.hasPrefix("-"), letters.allSatisfy(\.isLetter) {
                        if letters.contains("c") { commandString = true }
                        if letters.contains("s") { inline(name); return }
                    }
                    i += 1
                    continue
                }
                break
            }
            if i < args.count {
                if commandString {
                    // The script is read like any command: a wrapper around `swift build` is fine,
                    // a wrapper around `./probe` is not.
                    walk(args[i], depth: depth + 1)
                } else if args[i] == "-" {
                    inline(name)
                } else {
                    script(args[i], program: name)
                }
                return
            }
            if commandString { return }
            if !stdinFed, args.contains(where: HostExecAgentCode.infoFlags.contains) { return }
            inline(name)
        }

        mutating func awk(name: String, args: [String]) {
            var i = 0
            while i < args.count {
                let a = args[i]
                if a == "-f" || a == "-i" || a == "--file" || a == "--include" {
                    if i + 1 < args.count { script(args[i + 1], program: name) }
                    return
                }
                if a == "-F" || a == "-v" { i += 2; continue }
                if a.hasPrefix("-"), a.count > 1 { i += 1; continue }
                // An inline awk program is a text filter unless it reaches out to run something.
                let reachesOut = a.contains("system") || a.contains("|") || a.contains("getline")
                if reachesOut { inline(name) }
                return
            }
        }

        mutating func swift(args: [String], stdinFed: Bool) {
            let valueFlags: Set<String> = [
                "-I", "-L", "-F", "-module-name", "-sdk", "-target", "-Xcc", "-Xlinker", "-Xfrontend",
                "-swift-version", "-j", "--toolchain", "-toolchain", "-resource-dir",
                "-module-cache-path", "--package-path", "--scratch-path", "-C",
            ]
            var i = 0
            while i < args.count {
                let a = args[i]
                if a == "-e" { inline("swift"); return }
                if a == "-" { inline("swift"); return }
                if a.hasPrefix("-") { i += valueFlags.contains(a) ? 2 : 1; continue }
                if a == "repl" { inline("swift"); return }
                if HostExecAgentCode.swiftSubcommands.contains(a) { return }
                if a.contains("/") || a.hasSuffix(".swift") {
                    script(a, program: "swift")
                } else {
                    // `swift <word>` runs `swift-<word>` when no file of that name exists.
                    script(a, program: "swift", missingMeansSubcommand: true)
                }
                return
            }
            if !stdinFed, args.contains(where: HostExecAgentCode.infoFlags.contains) { return }
            inline("swift")
        }

        mutating func runFindExec(_ args: [String], depth: Int) {
            var i = 0
            while i < args.count {
                if ["-exec", "-execdir", "-ok", "-okdir"].contains(args[i]) {
                    var j = i + 1
                    var command: [String] = []
                    while j < args.count, args[j] != ";", args[j] != "+" {
                        command.append(args[j])
                        j += 1
                    }
                    runCommand(command, depth: depth + 1, argsFromStdin: false)
                    i = j
                }
                i += 1
            }
        }

        mutating func buildRecipe(name: String, args: [String]) {
            var file: String?
            var recipeDirectory = directory
            var i = 0
            while i < args.count {
                let a = args[i]
                if ["-f", "--file", "--makefile", "--justfile"].contains(a), i + 1 < args.count {
                    file = args[i + 1]; i += 2; continue
                }
                for prefix in ["--file=", "--makefile=", "--justfile="] where a.hasPrefix(prefix) {
                    file = String(a.dropFirst(prefix.count))
                }
                if ["-C", "--directory", "-d", "--working-directory"].contains(a), i + 1 < args.count {
                    recipeDirectory = HostExecAgentCode.join(recipeDirectory, args[i + 1]); i += 2; continue
                }
                i += 1
            }
            let defaults = name == "just"
                ? ["justfile", "Justfile", ".justfile"]
                : ["GNUmakefile", "makefile", "Makefile"]
            let primary = file ?? defaults[0]
            let alternatives = file == nil ? Array(defaults.dropFirst()) : []
            let saved = directory
            directory = recipeDirectory
            let produced = ([primary] + alternatives).contains(where: isProduced)
            directory = saved
            add(Finding(
                kind: .buildRecipe, program: name, path: primary, alternatives: alternatives,
                directory: recipeDirectory, producedInCommand: produced))
        }

        mutating func runOpen(_ args: [String]) {
            var i = 0
            while i < args.count {
                let a = args[i]
                if ["-a", "-b", "-o", "--stdout", "--stderr", "--stdin", "--env", "-u"].contains(a) {
                    i += 2
                    continue
                }
                if a == "--args" { return }
                if a.hasPrefix("-") { i += 1; continue }
                if !a.contains("://") {
                    let ext = (a as NSString).pathExtension.lowercased()
                    let trimmed = a.hasSuffix("/") ? String(a.dropLast()) : a
                    let trimmedExt = (trimmed as NSString).pathExtension.lowercased()
                    if ext.isEmpty && trimmedExt.isEmpty
                        || HostExecAgentCode.launchableExtensions.contains(ext)
                        || HostExecAgentCode.launchableExtensions.contains(trimmedExt)
                    {
                        add(Finding(kind: .binary, program: "open", path: trimmed, directory: directory,
                                    producedInCommand: isProduced(trimmed)))
                    }
                }
                i += 1
            }
        }
    }

    // MARK: - Lexing helpers

    /// Pulls every `$(…)`, backtick, `<(…)` and `>(…)` body out of `text` (outside single quotes),
    /// replacing each with ``placeholder``. The bodies run as commands, so the caller walks them.
    static func extractSubstitutions(_ text: String) -> (String, [String]) {
        let chars = Array(text)
        var out = ""
        var bodies: [String] = []
        var i = 0
        var singleQuoted = false
        var doubleQuoted = false
        while i < chars.count {
            let c = chars[i]
            if singleQuoted {
                out.append(c)
                if c == "'" { singleQuoted = false }
                i += 1
                continue
            }
            // Inside double quotes a `'` is literal, but `$(…)` and backticks still run.
            if c == "\"" { doubleQuoted.toggle(); out.append(c); i += 1; continue }
            if c == "'", !doubleQuoted { singleQuoted = true; out.append(c); i += 1; continue }
            if c == "\\", i + 1 < chars.count { out.append(c); out.append(chars[i + 1]); i += 2; continue }
            if (c == "$" || c == "<" || c == ">"), i + 1 < chars.count, chars[i + 1] == "(" {
                // `$((…))` is arithmetic, not a command.
                if c == "$", i + 2 < chars.count, chars[i + 2] == "(" {
                    out.append(c); i += 1; continue
                }
                var depth = 1
                var j = i + 2
                while j < chars.count, depth > 0 {
                    if chars[j] == "(" { depth += 1 } else if chars[j] == ")" { depth -= 1 }
                    if depth > 0 { j += 1 }
                }
                bodies.append(String(chars[(i + 2)..<min(j, chars.count)]))
                out += " " + placeholder + " "
                i = j + 1
                continue
            }
            if c == "`" {
                var j = i + 1
                while j < chars.count, chars[j] != "`" { j += 1 }
                bodies.append(String(chars[(i + 1)..<min(j, chars.count)]))
                out += " " + placeholder + " "
                i = j + 1
                continue
            }
            out.append(c)
            i += 1
        }
        return (out, bodies)
    }

    /// Strips subshell/grouping punctuation and background markers the segment splitter leaves on
    /// tokens (`(./probe)`, `{`, `&`).
    static func cleaned(_ tokens: [String]) -> [String] {
        var out: [String] = []
        for var t in tokens {
            if t == "&" || t == "(" || t == ")" || t == "}" { continue }
            while t.hasPrefix("(") { t.removeFirst() }
            while t.hasSuffix(")"), !t.contains("(") { t.removeLast() }
            if t.hasSuffix("&"), !t.hasSuffix(">&"), t.count > 1 { t.removeLast() }
            if !t.isEmpty { out.append(t) }
        }
        return out
    }

    struct Redirection {
        let op: String
        let target: String
        var writes: Bool { op.contains(">") && !op.hasPrefix("<") }
        var feedsStdin: Bool { op == "<" || op == "<<<" || op == "<>" }
    }

    /// Reads a redirection token (`>out`, `2>&1`, `<`, `<<<`, `&>>log`); nil for an ordinary word.
    static func redirection(_ token: String) -> Redirection? {
        var rest = Substring(token)
        while let first = rest.first, first.isNumber { rest = rest.dropFirst() }
        let ops = ["<<<", "&>>", "<>", "<&", ">&", "&>", ">>", ">|", "<", ">"]
        for op in ops where rest.hasPrefix(op) {
            // A bare number (`2`) with no operator is a word, handled by the guard below.
            return Redirection(op: op, target: String(rest.dropFirst(op.count)))
        }
        return nil
    }

    /// Removes redirections from a command's words, reporting whether stdin is fed from a file or
    /// a here-string (which, for an interpreter with no script, is its program).
    static func splitRedirections(_ tokens: [String]) -> (args: [String], stdinFed: Bool) {
        var args: [String] = []
        var stdinFed = false
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if let r = redirection(t) {
                var target = r.target
                if target.isEmpty, i + 1 < tokens.count {
                    target = tokens[i + 1]
                    i += 1
                }
                if r.feedsStdin, target != "/dev/null" { stdinFed = true }
                i += 1
                continue
            }
            args.append(t)
            i += 1
        }
        return (args, stdinFed)
    }

    /// Drops leading assignments and `sudo`, for the write scan's quick look at the program word.
    static func stripPrefixWords(_ tokens: [String]) -> [String] {
        var rest = tokens[...]
        while let first = rest.first,
              ShellLexer.isEnvAssignment(first) || ["sudo", "env", "command", "exec", "nohup", "time"].contains(first)
        {
            rest = rest.dropFirst()
        }
        return Array(rest)
    }

    /// What a compiler call writes: `-o X`, `-oX`, or the default output name.
    static func compilerOutputs(name: String, args: [String]) -> [String] {
        if let out = ShellLexer.flagValue(args, short: "-o", long: "--output") { return [out] }
        if let attached = args.first(where: { $0.hasPrefix("-o") && $0.count > 2 && !$0.hasPrefix("-o=") }) {
            return [String(attached.dropFirst(2))]
        }
        if args.contains("-c") || args.contains("-S") || args.contains("-E") { return [] }
        switch name {
        case "swiftc":
            let sources = args.filter { $0.hasSuffix(".swift") }
            let stems = sources.prefix(1).map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            return stems + ["main"]
        case "rustc":
            return args.filter { $0.hasSuffix(".rs") }.prefix(1)
                .map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        default:
            return ["a.out"]
        }
    }

    static func looksLikeSourceFile(_ word: String) -> Bool {
        word.contains("/") || ["ts", "tsx", "js", "jsx", "mjs", "cjs", "mts", "cts"]
            .contains((word as NSString).pathExtension.lowercased())
    }

    static func basename(_ token: String) -> String {
        (token as NSString).lastPathComponent
    }

    /// `directory` + `path`, as written (no filesystem access): absolute and `~` paths replace it.
    static func join(_ directory: String?, _ path: String) -> String {
        if path.hasPrefix("/") || path.hasPrefix("~") || path.hasPrefix("$") { return path }
        guard let directory, !directory.isEmpty else { return path }
        return (directory as NSString).appendingPathComponent(path)
    }

    /// A comparable form of a path as written, for matching a run against an earlier write:
    /// `./bin/x`, `bin//x` and `sub/../bin/x` all read `bin/x`. No filesystem access.
    static func normalize(_ path: String, directory: String?) -> String {
        let joined = join(directory, path)
        let absolute = joined.hasPrefix("/")
        var parts: [Substring] = []
        for component in joined.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".": continue
            case "..":
                if let last = parts.last, last != ".." { parts.removeLast() } else if !absolute { parts.append(component) }
            default: parts.append(component)
            }
        }
        let body = parts.joined(separator: "/")
        return absolute ? "/" + body : body
    }
}

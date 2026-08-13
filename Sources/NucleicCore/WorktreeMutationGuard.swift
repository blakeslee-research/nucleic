import Foundation

/// Names the worktree files a raw shell command writes (`echo … > f`, `cat > f`, `sed -i`, `tee`,
/// `dd of=`, …), so those writes can go through the **same lock/arbitration path a structured edit
/// takes** instead of being refused.
///
/// Why this changed. Structured edits (Edit/Write/MultiEdit, Codex `apply_patch`, the ACP edit) are
/// synthesized into `fileChange` events and landed as per-edit trunk commits, with conflict
/// arbitration on the touched paths. A file mutated by raw shell emits no `fileChange`, so it used
/// to skip conflict locking and never get its own trunk commit — and the approval layer answered
/// that by **denying** the command outright and steering the agent to the structured tool. Denial
/// was a blunt answer: `echo … >> CHANGELOG.md` and `sed -i` are ordinary, legitimate shell, and
/// refusing them costs the agent a round trip on work it had every right to do.
///
/// Nucleic now has the stack to allow them *safely* instead (docs/HYDRASHELL.md, docs/LOCKING.md §4):
///
/// 1. **Before the command runs**, the approval gate asks this type which worktree files the
///    command writes and arbitrates exactly those paths — the same `arbitrate` seam Edit/Write use.
///    A contended file queues the Bash call just as it would queue an edit; a granted one lets the
///    command through holding real locks.
/// 2. **After the command runs**, hydrashell — the agent's own shell — reports the redirection it
///    actually performed (HYDRASHELL §5.2) with a resolved path. The host claims the lock for anything
///    this static parse missed and lands the bytes into the trunk, so a shell write ends up tracked
///    exactly like a structured edit.
///
/// So this type's question changed from "is this command forbidden?" to "which worktree files does
/// this command write?". One denial survives: a mutation whose target **cannot be named
/// statically** — `patch` applying a diff, a glob, an unexpanded `$VAR`. We cannot lock what we
/// cannot name, so those still steer to the structured edit tool.
///
/// The parse stays deliberately conservative about what counts as *authoring* a file, so ordinary
/// build/tooling output is never dragged into the lock system: a redirection is a write only when
/// its producer is a plain content emitter (`make > build.log` and a compiler's `-o` are not), and
/// clearly-ephemeral destinations (`/tmp`, `/dev/null`, `$TMPDIR`, `.git/`) are never claimed.
///
/// **Every way of writing a file counts, not just redirection (2026-08-04).** This parse *is* the
/// gate — a `Bash` call it reads as writing nothing is allowed to run with no lock at all, and
/// hydrashell cannot catch that later: hydrashell observes redirections the *shell* performs, so bytes a child
/// process writes through its own descriptors leave no `redirect` event and never reach
/// `AppStore.claimShellWrite`. A guard that models only `>` and `sed -i` therefore hands a denied
/// agent a menu of one-line escapes, which is exactly what Codex sessions were found doing:
/// blocked on the `apply_patch` tool, they re-ran the identical patch as a shell command and it
/// sailed through unlocked. So the families below are modeled too — each one an ordinary way to
/// author a file, each previously invisible:
///
/// * **`apply_patch`** (Codex's own editor, invoked from the shell): the envelope names its files,
///   so they are locked exactly as the `apply_patch` *tool* call's are (LOCKING §4.6).
/// * **Copy/move/link** — `cp`, `mv`, `install`, `ln`, `rsync`: the destination is the write.
/// * **VCS content restores** — `git apply`/`am`/`stash pop` (targets live in the diff → denied),
///   `git checkout -- <paths>`/`git restore <paths>` (named → locked). These overwrite a file with
///   committed content, which clobbers a sibling's in-flight work as thoroughly as an edit does.
/// * **Inline interpreter programs** — `python3 -c`, `node -e`, `perl -e`, a `python3 - <<'PY'`
///   heredoc: the program text is *in* the command, so a file-write API in it is read and its
///   literal target locked (an unreadable target is denied). A program in a *file*
///   (`python3 build.py`, `bash script.sh`) stays out of scope — we can't see it, and it is
///   ordinary tooling far more often than it is an edit.
/// * **Nested shells** — `bash -c '…'`, `sudo sh -c '…'`: the payload is analyzed as its own
///   command line, so wrapping a write in one more shell hides nothing.
public enum WorktreeMutationGuard {

    /// What a shell command does to worktree files.
    public struct ShellWriteAnalysis: Sendable, Equatable {
        /// Files the command writes, exactly as the command spells them — relative to the command's
        /// cwd, or absolute. Nameable, therefore lockable: these are what the approval gate
        /// arbitrates before letting the command run.
        public let writes: [String]
        /// Mutations whose target cannot be named statically, as the offending fragment
        /// (`patch`, `sed -i` over a glob, `echo > $OUT`). These are still denied — a lock needs a
        /// path.
        public let unnameable: [String]

        public init(writes: [String], unnameable: [String]) {
            self.writes = writes
            self.unnameable = unnameable
        }

        public var isEmpty: Bool { writes.isEmpty && unnameable.isEmpty }
    }

    // MARK: - Public surface

    /// Every worktree file `command` writes, plus the mutations whose target can't be named.
    ///
    /// A relative target is resolved against the directory the segment runs in, which a `cd`
    /// earlier in the same command line moves: in `cd Sources && echo x > main.swift` the file is
    /// `Sources/main.swift`, and locking a bare `main.swift` would guard the wrong path. The walk
    /// therefore carries a running directory and gives up — reporting the target as unnameable
    /// rather than guessing — the moment it can't follow (`cd -`, `popd`, a subshell, a `cd $VAR`).
    /// Giving up is never a regression: an unnameable target is denied, which is what *every* one
    /// of these commands got before locks reached them at all.
    public static func analyze(command: String) -> ShellWriteAnalysis {
        analyze(command: command, depth: 0)
    }

    /// How many nested `bash -c` payloads deep the walk will follow before it stops looking. A
    /// couple of levels covers every real command (`sudo bash -c 'sh -c …'`); the bound is only
    /// here so a pathological command can't drive the recursion.
    private static let maxNestedShellDepth = 3

    private static func analyze(command: String, depth: Int) -> ShellWriteAnalysis {
        let (flattened, heredocs) = ShellLexer.stripHeredocs(command)
        var writes: [String] = []
        var unnameable: [String] = []
        var cwd: String? = ""  // relative to the shell's own cwd; nil once we've lost track
        for segment in ShellLexer.splitSegments(flattened) {
            let found = mutations(in: segment, heredocs: heredocs, depth: depth)
            for target in found.writes {
                if target.hasPrefix("/") {
                    writes.append(target)
                } else if let cwd {
                    writes.append(cwd.isEmpty ? target : joinPath(cwd, target))
                } else {
                    unnameable.append(target)
                }
            }
            unnameable.append(contentsOf: found.unnameable)
            cwd = advanced(cwd, over: segment)
        }
        return ShellWriteAnalysis(
            writes: orderedUnique(writes), unnameable: orderedUnique(unnameable))
    }

    /// The paths the approval gate should acquire locks on before letting `command` run: every
    /// nameable write target resolved to an absolute path against `workdir` (the directory the
    /// agent's shell runs in) and filtered to those that actually live inside it.
    ///
    /// Filtering to `workdir` is what keeps the lock system honest: `sudo tee /etc/hosts` writes a
    /// file, but not a *worktree* file, so it is none of the lock system's business (the risk
    /// classifier and the approval prompt still see it). A nil `workdir` — no run context — leaves
    /// the targets as written and lets the arbiter normalize them.
    public static func lockableWrites(command: String, workdir: String?) -> [String] {
        let writes = analyze(command: command).writes
        guard let workdir, !workdir.isEmpty else { return writes }
        let root = normalized(workdir)
        return orderedUnique(writes.compactMap { target -> String? in
            let clean = target.hasPrefix("/") ? normalized(target) : joinPath(root, target)
            guard clean.hasPrefix(root + "/") else { return nil }
            return clean
        })
    }

    /// Every **absolute** path `command` names, whether it reads or writes it.
    ///
    /// The rest of this type is about writes, because locking only cares about writes. The
    /// misrouted-prompt guard (`ProjectMisrouteScope`) cares about the opposite: a `cat` or a `cd`
    /// into another project's tree is exactly the tell it exists to catch, and it has to catch it
    /// on the *read* to halt the chat before any edit. So this is a deliberately coarse sweep of
    /// the tokenized command for absolute path operands, plus the analyzed write targets.
    ///
    /// Only absolute paths are returned: a relative one resolves inside the session's own worktree
    /// and can never be evidence of a misroute. Ephemeral destinations (`/tmp`, `/dev/null`, git
    /// plumbing) and anything the shell would still expand are dropped — the first is noise, the
    /// second isn't a path yet.
    public static func namedPaths(command: String, workdir: String?) -> [String] {
        let (flattened, _) = ShellLexer.stripHeredocs(command)
        var found: [String] = []
        for segment in ShellLexer.splitSegments(flattened) {
            for token in ShellLexer.tokenize(segment) {
                let clean = token.trimmingCharacters(in: CharacterSet(charactersIn: " \t'\""))
                guard clean.hasPrefix("/"), clean.count > 1 else { continue }
                guard isNameable(clean), !isEphemeral(clean) else { continue }
                found.append(normalized(clean))
            }
        }
        found.append(contentsOf: lockableWrites(command: command, workdir: workdir))
        return orderedUnique(found)
    }

    /// A human-readable denial when `command` mutates a worktree file in a way that **can't** be
    /// locked, because its target isn't statically nameable; nil otherwise (including for writes
    /// that are nameable — those are arbitrated and allowed, not denied).
    public static func denialReason(command: String) -> String? {
        let unnameable = analyze(command: command).unnameable
        guard let culprit = unnameable.first else { return nil }
        return denialMessage(culprit: culprit)
    }

    // MARK: - Segment analysis

    /// The worktree writes one command segment performs, split into nameable targets and
    /// mutations whose target can't be resolved without running the shell.
    ///
    /// `heredocs` are the bodies lifted out of the *whole* command line, not just this segment —
    /// ``ShellLexer/stripHeredocs(_:)`` flattens before the split, so per-segment attribution is
    /// gone by here. That only matters for the two readers that consult them (a patch envelope, an
    /// interpreter reading its program from stdin), and both look for a body whose *content* fits,
    /// so a stray heredoc belonging to another segment is passed over rather than misread.
    private static func mutations(
        in segment: String, heredocs: [String], depth: Int
    ) -> (writes: [String], unnameable: [String]) {
        let (commandText, redirectTargets) = splitRedirections(segment)
        let rawTokens = ShellLexer.tokenize(commandText)
        guard !rawTokens.isEmpty else { return ([], []) }
        let tokens = ShellLexer.stripLeadingPrefixes(
            ShellLexer.stripBodyIntroducers(rawTokens))
        guard let first = tokens.first else { return ([], []) }
        let cmd = commandBasename(first)
        let args = Array(tokens.dropFirst()).filter { !$0.isEmpty }

        var writes: [String] = []
        var unnameable: [String] = []

        /// Record `paths` as this command's targets, sorting each into nameable/not and dropping
        /// throwaway destinations. `culprit` names the mutation when a path can't be resolved.
        func claim(_ paths: [String], culprit: String, requireTarget: Bool) {
            let interesting = paths.filter { !isEphemeral($0) }
            if interesting.isEmpty {
                // Either everything went somewhere throwaway (fine) or the command named no file at
                // all — for a mutator whose target is implicit (`patch` reading a diff) that second
                // case is precisely the one we can't lock.
                if requireTarget && paths.isEmpty { unnameable.append(culprit) }
                return
            }
            for path in interesting {
                if isNameable(path) { writes.append(path) } else { unnameable.append("\(culprit) \(path)") }
            }
        }

        // 1. In-place editors / file-writing utilities — the file operand IS the mutation target,
        //    regardless of any redirection.
        switch cmd {
        case "sed":
            if hasInPlaceFlag(args, letter: "i") {
                claim(scriptToolOperands(args, scriptFlags: ["-e", "--expression", "-f", "--file"]),
                      culprit: "sed -i", requireTarget: true)
            }
        case "perl":
            if hasInPlaceFlag(args, letter: "i") {
                claim(perlOperands(args), culprit: "perl -i", requireTarget: true)
            }
        case "awk", "gawk", "mawk":
            // GNU awk in-place is `-i inplace` / `-iinplace`.
            if args.contains(where: { $0 == "inplace" || $0.hasSuffix("=inplace") || $0 == "-iinplace" }) {
                claim(scriptToolOperands(args, scriptFlags: ["-f", "--file", "--source"],
                                         valueFlags: ["-v", "-i", "--assign"]),
                      culprit: "awk -i inplace", requireTarget: true)
            }
        case "ed":
            // `ed` edits its file operand in place from a script on stdin.
            claim(ShellLexer.positionals(args, valueFlags: []), culprit: "ed", requireTarget: true)
        case "patch":
            // Without an explicit operand the target lives inside the diff, which we can't read.
            var targets = ShellLexer.positionals(args, valueFlags: patchValueFlags)
            if let out = ShellLexer.flagValue(args, short: "-o", long: "--output") { targets.append(out) }
            claim(targets, culprit: "patch", requireTarget: true)
        case "tee":
            // tee's non-flag operands are the files it writes; `-a` (append) takes no value.
            claim(ShellLexer.positionals(args, valueFlags: []), culprit: "tee", requireTarget: false)
        case "dd":
            if let of = args.first(where: { $0.hasPrefix("of=") }) {
                claim([String(of.dropFirst(3))], culprit: "dd of=", requireTarget: false)
            }
        case "truncate":
            claim(ShellLexer.positionals(args, valueFlags: ["-s", "--size", "-r", "--reference"]),
                  culprit: "truncate", requireTarget: false)
        case "apply_patch", "applypatch":
            // Codex's editor, run as a shell command. The envelope names the files it writes, so
            // they lock exactly like the `apply_patch` *tool* call's do — this is the shape a
            // Codex session reaches for the moment the tool call itself is denied. An envelope we
            // can't see (`apply_patch < patch.txt`, or one piped in) leaves nothing to lock.
            claim(patchEnvelopeTargets(args: args, heredocs: heredocs),
                  culprit: "apply_patch", requireTarget: true)
        case "cp", "mv", "install", "ln", "rsync":
            let copied = copyTargets(cmd: cmd, args: args)
            claim(copied.writes, culprit: cmd, requireTarget: false)
            unnameable.append(contentsOf: copied.unnameable)
        case "git":
            let restored = gitWorktreeWrites(args)
            claim(restored.writes, culprit: "git", requireTarget: false)
            unnameable.append(contentsOf: restored.unnameable)
        default:
            break
        }

        // 1b. A program written inline on the command line (`python3 -c …`, `node -e …`, a
        //     `python3 - <<'PY'` heredoc). The text is right there, so a file-write API in it is
        //     read and its literal target claimed.
        if let programFlags = inlineProgramFlags[cmd] {
            let programs = inlinePrograms(
                cmd: cmd, args: args, flags: programFlags, heredocs: heredocs)
            for program in programs {
                let found = inlineWriteTargets(in: program)
                claim(found.writes, culprit: "\(cmd) -c", requireTarget: false)
                unnameable.append(contentsOf: found.unnameable.map { "\(cmd) -c: \($0)" })
            }
        }

        // 1c. A nested shell (`bash -c '…'`, `sudo sh -c '…'`). Its payload is a command line in
        //     its own right; analyzing it here is what keeps one more layer of shell from being a
        //     way around everything above. Targets come back already filtered, so they bypass
        //     `claim` and merge directly.
        if nestedShells.contains(cmd), depth < maxNestedShellDepth,
            let payload = nestedShellPayload(args)
        {
            let inner = analyze(command: payload, depth: depth + 1)
            writes.append(contentsOf: inner.writes)
            unnameable.append(contentsOf: inner.unnameable)
        }

        // 2. Output redirection (`>`, `>>`) whose producer is a plain content emitter — the
        //    "hand-write a file's contents" shape (`echo … > f`, `cat > f`, `sed … > f`). A build
        //    tool's redirected output (`make > build.log`) is an artifact, not an edit, and is
        //    deliberately left alone.
        if contentEmitters.contains(cmd) {
            claim(redirectTargets, culprit: "\(cmd) >", requireTarget: false)
        }
        return (writes, unnameable)
    }

    /// Commands that emit text to stdout, so redirecting them into a file authors that file's
    /// contents by hand — as opposed to build/compiler tools whose file output is a legitimate
    /// artifact and must not be pulled into the lock system.
    private static let contentEmitters: Set<String> = [
        "echo", "printf", "cat", "tee", "yes", "jq", "sed", "awk", "gawk",
    ]

    /// `patch` flags that consume the following argument, so its file operand is read correctly.
    private static let patchValueFlags: Set<String> = [
        "-p", "--strip", "-i", "--input", "-o", "--output", "-d", "--directory",
        "-r", "--reject-file", "-b", "--suffix", "-D", "--ifdef", "-F", "--fuzz",
        "-z", "--backup-suffix", "-V", "--version-control",
    ]

    // MARK: - `apply_patch` run from the shell

    /// The paths a patch envelope carried *inside a shell command* writes — the heredoc form
    /// (`apply_patch <<'EOF' … EOF`) or the envelope passed as one argument.
    ///
    /// The envelope parser is ``CodexToolGate/patchPaths(in:)`` rather than a second copy: the
    /// exact same text reaches Nucleic as an `apply_patch` *tool* call (LOCKING §4.6), and a shell
    /// invocation of it must lock the same files as the tool call does — two parsers would be two
    /// answers to one question.
    private static func patchEnvelopeTargets(args: [String], heredocs: [String]) -> [String] {
        var paths: [String] = []
        for source in args + heredocs where source.contains("*** Begin Patch") {
            for path in CodexToolGate.patchPaths(in: source) where !paths.contains(path) {
                paths.append(path)
            }
        }
        return paths
    }

    // MARK: - Copy / move / link

    /// Flags of the copy family that consume the following argument, so the operand walk doesn't
    /// mistake a flag's value (`install -m 644`) for a source or destination.
    private static let copyValueFlags: [String: Set<String>] = [
        "cp": ["-t", "--target-directory", "-S", "--suffix"],
        "mv": ["-t", "--target-directory", "-S", "--suffix"],
        "ln": ["-t", "--target-directory", "-S", "--suffix"],
        "install": [
            "-t", "--target-directory", "-m", "--mode", "-o", "--owner", "-g", "--group",
            "-S", "--suffix", "--strip-program", "-Z", "--context",
        ],
        "rsync": [
            "-e", "--rsh", "--rsync-path", "--exclude", "--include", "--exclude-from",
            "--include-from", "--files-from", "--chmod", "--chown", "--log-file", "--partial-dir",
            "--temp-dir", "-T", "--compare-dest", "--copy-dest", "--link-dest", "--backup-dir",
            "--suffix", "--bwlimit", "--timeout", "--port", "--out-format", "--max-size",
            "--min-size", "--modify-window", "--block-size", "-B",
        ],
    ]

    /// What a `cp`/`mv`/`install`/`ln`/`rsync` writes: its destination.
    ///
    /// A destination *directory* is still nameable — the file that lands in it is
    /// `dir/basename(source)` — so `cp a.swift Sources/` locks `Sources/a.swift` rather than being
    /// refused. What can't be named is a **recursive** copy (`cp -r`, `rsync -a`): the set of files
    /// it writes lives in the source tree, which we would have to walk to know, so it is refused
    /// the same way `patch` is.
    private static func copyTargets(
        cmd: String, args: [String]
    ) -> (writes: [String], unnameable: [String]) {
        // `install -d` only creates directories.
        if cmd == "install", args.contains(where: { $0 == "-d" || $0 == "--directory" }) {
            return ([], [])
        }
        let operands = ShellLexer.positionals(args, valueFlags: copyValueFlags[cmd] ?? [])
            .filter { !$0.isEmpty }

        // An explicit `-t DIR` moves the destination off the end of the operand list.
        if let directory = ShellLexer.flagValue(args, short: "-t", long: "--target-directory") {
            if isRecursiveCopy(args) { return ([], refusal(cmd, directory)) }
            return intoDirectory(directory, sources: operands, culprit: cmd)
        }

        guard let destination = operands.last else { return ([], []) }
        let sources = Array(operands.dropLast())

        // `ln target` links `./basename(target)`; every other one-operand form writes nothing.
        guard !sources.isEmpty else {
            guard cmd == "ln", isNameable(destination) else { return ([], []) }
            let name = (destination as NSString).lastPathComponent
            return name.isEmpty ? ([], []) : ([name], [])
        }
        if isRecursiveCopy(args) { return ([], refusal(cmd, destination)) }
        // More than one source, or a trailing slash, means the destination is a directory.
        if sources.count > 1 || destination.hasSuffix("/") {
            return intoDirectory(destination, sources: sources, culprit: cmd)
        }
        return ([destination], [])
    }

    /// Whether a copy carries a recursive/archive flag, including inside a short cluster (`-av`).
    private static func isRecursiveCopy(_ args: [String]) -> Bool {
        for arg in args {
            if arg == "--recursive" || arg == "--archive" { return true }
            guard arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.count > 1 else { continue }
            if arg.dropFirst().contains(where: { $0 == "r" || $0 == "R" || $0 == "a" }) { return true }
        }
        return false
    }

    /// The files `sources` land as inside `directory` — one `directory/basename(source)` each.
    /// A source we can't name (a glob, a `$VAR`, a directory's contents via a trailing slash)
    /// lands under a name we can't predict, so it is refused instead.
    private static func intoDirectory(
        _ directory: String, sources: [String], culprit: String
    ) -> (writes: [String], unnameable: [String]) {
        guard !isEphemeral(directory) else { return ([], []) }
        guard isNameable(directory) else { return ([], ["\(culprit) \(directory)"]) }
        var writes: [String] = []
        var unnameable: [String] = []
        for source in sources {
            let name = (source as NSString).lastPathComponent
            guard isNameable(source), !source.hasSuffix("/"), !name.isEmpty,
                name != ".", name != ".."
            else {
                unnameable.append("\(culprit) \(source)")
                continue
            }
            writes.append(
                directory.hasSuffix("/") ? "\(directory)\(name)" : "\(directory)/\(name)")
        }
        return (writes, unnameable)
    }

    /// A refusal for `command` writing `destination`, suppressed when the destination is
    /// throwaway — `cp -r build /tmp/snapshot` is nobody's business but the agent's.
    private static func refusal(_ command: String, _ destination: String) -> [String] {
        isEphemeral(destination) ? [] : ["\(command) \(destination)"]
    }

    // MARK: - VCS content restores

    /// The worktree files a `git` invocation overwrites with committed content.
    ///
    /// Only the ops that put *file content* back are modeled. A commit, a branch switch, a
    /// push/fetch write no tracked file this session could be holding, and `git clean`/`reset` are
    /// destructive ops the risk classifier owns — the same line `rm` sits on. What's here is the
    /// set that silently replaces a sibling's in-flight file: an applied diff (targets inside the
    /// patch, so refused like `patch`) and a named path restore (locked).
    private static func gitWorktreeWrites(_ args: [String]) -> (writes: [String], unnameable: [String]) {
        let operands = ShellLexer.positionals(
            args, valueFlags: ["-C", "-c", "--git-dir", "--work-tree", "--exec-path", "--namespace"])
        guard let sub = operands.first else { return ([], []) }
        switch sub {
        case "apply", "am":
            // Inspection-only runs touch nothing; `--cached`/`--index-only` stop at the index.
            let inspection: Set<String> = [
                "--check", "--stat", "--numstat", "--summary", "--cached", "--index-only",
                "--abort", "--quit",
            ]
            if args.contains(where: { inspection.contains($0) }) { return ([], []) }
            return ([], ["git \(sub)"])
        case "stash":
            // `pop`/`apply` write stashed content back over the worktree. A plain `git stash`
            // (push) reverts tracked files, which the interceptor's git observation already sees
            // and which is an ordinary VCS op, not an edit.
            let action = operands.dropFirst().first ?? "push"
            return ["pop", "apply"].contains(action) ? ([], ["git stash \(action)"]) : ([], [])
        case "checkout", "restore":
            return gitRestoreTargets(sub: sub, args: args, operands: operands)
        default:
            return ([], [])
        }
    }

    /// The pathspecs a `git checkout`/`git restore` writes into the worktree.
    ///
    /// The pathspecs are what follows `--`; without one, `git restore`'s operands are pathspecs by
    /// definition, while `git checkout <rev>` alone is a branch switch and only a *second* operand
    /// can be a path. A pathspec naming a set rather than a file (`.`, a directory, a glob) can't
    /// be locked, so it is refused.
    private static func gitRestoreTargets(
        sub: String, args: [String], operands: [String]
    ) -> (writes: [String], unnameable: [String]) {
        // `git restore --staged` alone stops at the index; `--worktree` brings the file back in.
        if sub == "restore", args.contains(where: { $0 == "--staged" || $0 == "-S" }),
            !args.contains(where: { $0 == "--worktree" || $0 == "-W" })
        {
            return ([], [])
        }
        let pathspecs: [String]
        if let dash = args.firstIndex(of: "--") {
            pathspecs = Array(args[args.index(after: dash)...])
        } else if sub == "restore" {
            pathspecs = Array(operands.dropFirst())
        } else {
            let rest = Array(operands.dropFirst())
            pathspecs = rest.count >= 2 ? Array(rest.dropFirst()) : []
        }
        var writes: [String] = []
        var unnameable: [String] = []
        for spec in pathspecs where !spec.isEmpty {
            if spec == "." || spec == ".." || spec.hasSuffix("/") || !isNameable(spec) {
                unnameable.append("git \(sub) \(spec)")
            } else {
                writes.append(spec)
            }
        }
        return (writes, unnameable)
    }

    // MARK: - Inline interpreter programs

    /// Interpreters whose program can arrive *on the command line*, and the flags that carry it.
    /// A program passed this way is part of the command, so it can be read; a program in a file
    /// (`python3 build.py`) can't be, and stays out of scope for the same reason `bash script.sh`
    /// does — it is ordinary tooling far more often than it is an edit.
    private static let inlineProgramFlags: [String: Set<String>] = [
        "python": ["-c"], "python3": ["-c"], "python2": ["-c"],
        "node": ["-e", "--eval", "-p", "--print"], "bun": ["-e", "--eval"],
        "ruby": ["-e"], "perl": ["-e", "-E"], "php": ["-r"],
    ]

    /// The program texts an interpreter invocation carries: each `-c`/`-e` payload, plus a heredoc
    /// body when the program is being read from stdin (`python3 - <<'PY'`).
    private static func inlinePrograms(
        cmd: String, args: [String], flags: Set<String>, heredocs: [String]
    ) -> [String] {
        var programs: [String] = []
        var skipNext = false
        var sawProgramFlag = false
        for (index, arg) in args.enumerated() {
            if skipNext { skipNext = false; continue }
            // Attached form: `--eval=…`.
            if let flag = flags.first(where: { arg.hasPrefix("\($0)=") }) {
                programs.append(String(arg.dropFirst(flag.count + 1)))
                sawProgramFlag = true
                continue
            }
            // Exact flag, or a bundled short cluster carrying it (`perl -pe`, `ruby -ne`).
            let isProgramFlag =
                flags.contains(arg)
                || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.count > 2
                    && arg.dropFirst().allSatisfy(\.isLetter)
                    && arg.dropFirst().contains { flags.contains("-\($0)") })
            guard isProgramFlag else { continue }
            sawProgramFlag = true
            if index + 1 < args.count {
                programs.append(args[index + 1])
                skipNext = true
            }
        }
        // Reading the program from stdin. Only when no script *file* operand was given, so
        // `python3 build.py` — whose program we can't see anyway — is never handed an unrelated
        // heredoc from elsewhere on the command line.
        if !sawProgramFlag {
            let operands = ShellLexer.positionals(args, valueFlags: [])
                .filter { !$0.isEmpty && $0 != "-" }
            if operands.isEmpty { programs.append(contentsOf: heredocs) }
        }
        return programs
    }

    /// Where a write call keeps the path it writes.
    private enum PathPosition {
        /// `writeFileSync('f', …)`, `open('f', 'w')`.
        case firstArgument
        /// `shutil.move(src, 'f')`, `fs.copyFileSync(src, 'f')` — the destination is the write.
        case secondArgument
        /// `Path('f').write_text(…)` — the path is the receiver, before the call.
        case receiver
    }

    /// One file-writing API, as it appears in program text. `requiresWriteMode` marks the calls
    /// that are only writes when opened for writing — `open('f')` reads, `open('f', 'w')` authors.
    private struct WriteCall {
        let token: String
        let path: PathPosition
        let requiresWriteMode: Bool

        init(_ token: String, _ path: PathPosition, requiresWriteMode: Bool = false) {
            self.token = token
            self.path = path
            self.requiresWriteMode = requiresWriteMode
        }
    }

    /// The file-writing calls this parse recognizes across the inline-program interpreters.
    /// Deliberately a short list of unambiguous ones: a call that isn't here reads as no write at
    /// all, which is the same posture the redirection parse takes toward build tools.
    private static let writeCalls: [WriteCall] = [
        // Python's `open(…, 'w')`, Ruby's `File.open(…, 'w')`, Perl's `open(FH, '>', …)`.
        WriteCall("open(", .firstArgument, requiresWriteMode: true),
        WriteCall("writeFileSync(", .firstArgument),
        WriteCall("appendFileSync(", .firstArgument),
        WriteCall("writeFile(", .firstArgument),
        WriteCall("appendFile(", .firstArgument),
        WriteCall("createWriteStream(", .firstArgument),
        WriteCall("File.write(", .firstArgument),
        WriteCall("IO.write(", .firstArgument),
        WriteCall("write_text(", .receiver),
        WriteCall("write_bytes(", .receiver),
        WriteCall("copyfile(", .secondArgument),
        WriteCall("copyFileSync(", .secondArgument),
        WriteCall("renameSync(", .secondArgument),
        WriteCall("os.rename(", .secondArgument),
        WriteCall("os.replace(", .secondArgument),
        WriteCall("shutil.copy(", .secondArgument),
        WriteCall("shutil.copy2(", .secondArgument),
        WriteCall("shutil.move(", .secondArgument),
        WriteCall("File.rename(", .secondArgument),
    ]

    /// The files an inline program writes, and the writes whose target it doesn't spell out.
    ///
    /// A program that writes through a path it *builds* (`open(dest, 'w')`, a joined path, an
    /// f-string) is refused rather than guessed at — the same rule the shell side applies to
    /// `echo … > $OUT`. A program with no write call at all is not a mutation and passes silently,
    /// which is the overwhelming majority of `python3 -c` / `node -e` one-liners.
    private static func inlineWriteTargets(
        in program: String
    ) -> (writes: [String], unnameable: [String]) {
        var writes: [String] = []
        var unnameable: [String] = []
        let chars = Array(program)
        for call in writeCalls {
            var searchStart = program.startIndex
            while let found = program.range(of: call.token, range: searchStart..<program.endIndex) {
                searchStart = found.upperBound
                switch call.path {
                case .receiver:
                    // `Path('f').write_text(…)`: the last literal before the call names the file.
                    if let literal = quotedLiterals(in: String(program[program.startIndex..<found.lowerBound])).last,
                        isPathLike(literal)
                    {
                        writes.append(literal)
                    } else {
                        unnameable.append(call.token)
                    }
                case .firstArgument, .secondArgument:
                    let openParen = program.distance(from: program.startIndex, to: found.upperBound) - 1
                    let literals = topLevelArguments(chars, afterParenAt: openParen)
                        .map(soleQuotedLiteral)
                    if call.requiresWriteMode {
                        // No write mode among the arguments means this call only reads.
                        guard let mode = writeMode(among: literals) else { continue }
                        // Perl's two-argument `open(FH, ">out.txt")` folds mode and path together.
                        if let folded = pathFromModeLiteral(mode), isPathLike(folded) {
                            writes.append(folded)
                        } else if let path = literals.compactMap({ $0 })
                            .first(where: { $0 != mode && isPathLike($0) })
                        {
                            writes.append(path)
                        } else {
                            unnameable.append(call.token)
                        }
                        continue
                    }
                    let wanted = call.path == .secondArgument ? 1 : 0
                    if wanted < literals.count, let path = literals[wanted], isPathLike(path) {
                        writes.append(path)
                    } else {
                        unnameable.append(call.token)
                    }
                }
            }
        }
        return (writes, unnameable)
    }

    /// The top-level arguments of a call whose `(` sits at `parenIndex`, split on commas that
    /// aren't inside a nested call, a bracket, or a quote. Stops at the matching `)`.
    private static func topLevelArguments(_ chars: [Character], afterParenAt parenIndex: Int) -> [String] {
        guard parenIndex >= 0, parenIndex < chars.count, chars[parenIndex] == "(" else { return [] }
        var arguments: [String] = []
        var current = ""
        var depth = 0
        var quote: Character? = nil
        var index = parenIndex
        while index < chars.count {
            let c = chars[index]
            index += 1
            if let q = quote {
                current.append(c)
                if c == q { quote = nil }
                continue
            }
            switch c {
            case "'", "\"":
                quote = c
                current.append(c)
            case "(", "[", "{":
                depth += 1
                if depth > 1 { current.append(c) }
            case ")", "]", "}":
                depth -= 1
                if depth == 0 {
                    arguments.append(current)
                    return arguments
                }
                current.append(c)
            case "," where depth == 1:
                arguments.append(current)
                current = ""
            default:
                current.append(c)
            }
        }
        arguments.append(current)
        return arguments
    }

    /// The string an argument is, when it is nothing but one quoted literal — the only shape whose
    /// value we know without running the program.
    private static func soleQuotedLiteral(_ argument: String) -> String? {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, let quote = trimmed.first, quote == "'" || quote == "\"",
            trimmed.last == quote
        else { return nil }
        let inner = String(trimmed.dropFirst().dropLast())
        return inner.contains(quote) ? nil : inner
    }

    /// Every quoted literal in a fragment of program text, in order.
    private static func quotedLiterals(in text: String) -> [String] {
        var literals: [String] = []
        var current = ""
        var quote: Character? = nil
        for c in text {
            if let q = quote {
                if c == q {
                    literals.append(current)
                    current = ""
                    quote = nil
                } else {
                    current.append(c)
                }
                continue
            }
            if c == "'" || c == "\"" { quote = c }
        }
        return literals
    }

    /// The literal among a call's arguments that opens the file for *writing* — a Python/Ruby mode
    /// string (`w`, `a`, `wb`, `r+`) or a Perl mode operator (`>`, `>>`), nil when the call only
    /// reads.
    private static func writeMode(among literals: [String?]) -> String? {
        for case let literal? in literals {
            if literal.hasPrefix(">") { return literal }
            let modeCharacters = Set("rwaxbt+U")
            guard !literal.isEmpty, literal.count <= 3, literal.allSatisfy({ modeCharacters.contains($0) })
            else { continue }
            if literal.contains(where: { "wax+".contains($0) }) { return literal }
        }
        return nil
    }

    /// The path folded into a Perl two-argument mode literal (`">out.txt"` → `out.txt`), nil when
    /// the literal is a bare mode operator.
    private static func pathFromModeLiteral(_ literal: String) -> String? {
        guard literal.hasPrefix(">") else { return nil }
        let path = literal.drop(while: { $0 == ">" }).trimmingCharacters(in: .whitespaces)
        return path.isEmpty ? nil : path
    }

    /// Whether a literal reads as a path rather than as some other string the call happened to
    /// take. Deliberately strict: an unrecognized shape is refused (we can't lock what we can't
    /// recognize), never silently allowed.
    private static func isPathLike(_ literal: String) -> Bool {
        guard !literal.isEmpty, !literal.contains(" ") else { return false }
        return literal.contains("/") || literal.contains(".")
    }

    // MARK: - Nested shells

    /// Shells whose `-c` payload is analyzed as a command line of its own.
    private static let nestedShells: Set<String> = ["bash", "sh", "zsh", "dash", "ksh", "hydrashell"]

    /// The command string a nested shell invocation runs, from a bash-style `-c` (including the
    /// combined `-lc` / `-euc` forms), or nil when the invocation carries none.
    private static func nestedShellPayload(_ args: [String]) -> String? {
        var iterator = args.makeIterator()
        while let arg = iterator.next() {
            if arg == "--" { return nil }
            guard arg.hasPrefix("-"), !arg.hasPrefix("--") else { continue }
            let flags = arg.dropFirst()
            guard !flags.isEmpty, flags.allSatisfy(\.isLetter), flags.hasSuffix("c") else { continue }
            while let candidate = iterator.next() {
                if candidate == "--" { return iterator.next() }
                if candidate.count > 1, candidate.hasPrefix("-") { continue }
                return candidate
            }
            return nil
        }
        return nil
    }

    // MARK: - Following `cd` across a command line

    /// The directory the *next* segment runs in, given the directory this one ran in. Returns nil
    /// ("lost track") for anything whose destination we can't compute statically — a bare `cd`
    /// (home), `cd -`, `popd`, a `cd "$DIR"`, or a subshell, whose directory change is scoped in a
    /// way this flat segment walk doesn't model.
    private static func advanced(_ cwd: String?, over segment: String) -> String? {
        guard let cwd else { return nil }
        let (commandText, _) = splitRedirections(segment)
        var tokens = ShellLexer.tokenize(commandText)
        // A subshell (`(cd x && …)`) scopes its own cd; rather than model that, stop following.
        if tokens.first?.hasPrefix("(") == true || tokens.contains(")") { return nil }
        tokens = ShellLexer.stripLeadingPrefixes(ShellLexer.stripBodyIntroducers(tokens))
        guard let head = tokens.first else { return cwd }
        switch commandBasename(head) {
        case "cd", "pushd":
            guard let dest = ShellLexer.positionals(Array(tokens.dropFirst()), valueFlags: [])
                .first(where: { !$0.isEmpty }), isNameable(dest), dest != "-"
            else { return nil }
            return dest.hasPrefix("/") ? normalized(dest) : joinPath(cwd, dest)
        case "popd":
            return nil
        default:
            return cwd
        }
    }

    /// Lexically join two path fragments and collapse `.`/`..`, preserving whether the result is
    /// absolute. Purely textual — these paths name files that may not exist yet, so nothing here
    /// may touch the filesystem.
    private static func joinPath(_ base: String, _ relative: String) -> String {
        normalized(base.isEmpty ? relative : "\(base)/\(relative)")
    }

    private static func normalized(_ path: String) -> String {
        let absolute = path.hasPrefix("/")
        var stack: [String] = []
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..":
                if let last = stack.last, last != ".." { stack.removeLast() }
                else if !absolute { stack.append("..") }
            default: stack.append(String(component))
            }
        }
        return (absolute ? "/" : "") + stack.joined(separator: "/")
    }

    // MARK: - Operand extraction

    /// File operands of a "script tool" — `sed`/`awk`, whose first positional is the *program*
    /// unless the program was supplied by a flag (`-e`, `-f`). Drops that leading program so only
    /// the files remain.
    private static func scriptToolOperands(
        _ args: [String], scriptFlags: Set<String>, valueFlags: Set<String> = []
    ) -> [String] {
        let consuming = valueFlags.union(scriptFlags)
        let positionals = ShellLexer.positionals(args, valueFlags: consuming).filter { !$0.isEmpty }
        let scriptGivenByFlag = args.contains { arg in
            scriptFlags.contains(arg) || scriptFlags.contains(where: { arg.hasPrefix("\($0)=") })
        }
        return scriptGivenByFlag ? positionals : Array(positionals.dropFirst())
    }

    /// File operands of a `perl` one-liner. Perl's program arrives in `-e`/`-E`, which may be
    /// bundled (`-pi -e`, `-pe`), so a value-flag set can't find it — scan for any short cluster
    /// carrying `e` and skip the argument it consumes. With no `-e` the first positional is a
    /// script file and is dropped, as with `sed`.
    private static func perlOperands(_ args: [String]) -> [String] {
        var files: [String] = []
        var sawProgramFlag = false
        var skipNext = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            guard arg.hasPrefix("-"), arg != "-" else { files.append(arg); continue }
            if arg.hasPrefix("--") { continue }
            let letters = arg.dropFirst().prefix(while: { $0 != "." })
            if letters.contains("e") || letters.contains("E") { sawProgramFlag = true; skipNext = true }
        }
        return sawProgramFlag ? files : Array(files.dropFirst())
    }

    // MARK: - Redirection parsing

    /// Splits a segment into its command text (every redirection removed) and the targets of its
    /// **output** redirections (`>`, `>>`, `>|`, `&>`, `2>`). Input redirections are dropped from
    /// the command text but not reported — they write nothing. Fd duplication (`>&1`, `2>&1`) and
    /// process substitution (`>(…)`) are not plain file writes and are skipped. Handles both the
    /// spaced (`> file`) and attached (`>file`, `1>file`) forms; heredocs are already stripped by
    /// the caller.
    ///
    /// Removing redirections from the command text is what lets the operand readers above work:
    /// `patch -p1 < changes.diff` must tokenize as `patch -p1`, not as a `patch` with two
    /// positional operands, or the diff would be mistaken for the file being patched.
    static func splitRedirections(_ segment: String) -> (command: String, writeTargets: [String]) {
        var command = ""
        var targets: [String] = []
        let chars = Array(segment)
        var i = 0
        var quote: Character? = nil
        while i < chars.count {
            let c = chars[i]
            if let q = quote { command.append(c); if c == q { quote = nil }; i += 1; continue }
            if c == "'" || c == "\"" { quote = c; command.append(c); i += 1; continue }
            guard c == ">" || c == "<" else { command.append(c); i += 1; continue }

            // A leading fd digit (`2>`, `1>`) was already appended to `command`; drop it back off,
            // along with an `&` from the `&>` form.
            var fdDigits = ""
            while let last = command.last, last.isNumber { fdDigits.insert(last, at: fdDigits.startIndex); command.removeLast() }
            if fdDigits.isEmpty, command.last == "&" { command.removeLast() }

            let isWrite = c == ">"
            var j = i + 1
            if j < chars.count && chars[j] == c { j += 1 }               // ">>" / "<<"
            if j < chars.count && chars[j] == "|" { j += 1 }             // ">|"
            if j < chars.count && chars[j] == "&" {                      // ">&2", "<&-": fd dup
                j += 1
                while j < chars.count && !chars[j].isWhitespace { j += 1 }
                i = j
                continue
            }
            if j < chars.count && chars[j] == "(" {                      // ">(…)": process substitution
                command.append(fdDigits)
                command.append(c)
                i += 1
                continue
            }
            while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }

            var target = ""
            var tq: Character? = nil
            while j < chars.count {
                let d = chars[j]
                if let q = tq { if d == q { tq = nil } else { target.append(d) }; j += 1; continue }
                if d == "'" || d == "\"" { tq = d; j += 1; continue }
                if d == " " || d == "\t" || d == ">" || d == "<" || d == "|" { break }
                target.append(d)
                j += 1
            }
            if isWrite && !target.isEmpty { targets.append(target) }
            command.append(" ")
            i = j
        }
        return (command, targets)
    }

    // MARK: - Helpers

    /// Whether a write target is a throwaway/out-of-tree destination the lock system should never
    /// claim (`/dev/null`, `/tmp/…`, `$TMPDIR/…`, macOS per-user temp, fd targets, git plumbing).
    static func isEphemeral(_ rawTarget: String) -> Bool {
        let t = rawTarget.trimmingCharacters(in: CharacterSet(charactersIn: " \t'\""))
        if t.isEmpty || t == "-" { return true }
        if t.hasPrefix("&") { return true }              // fd dup (>&1)
        let ephemeralPrefixes = [
            "/dev/", "/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/", "/var/folders/",
            "$TMPDIR", "${TMPDIR", "/dev/null",
        ]
        if ephemeralPrefixes.contains(where: { t.hasPrefix($0) }) { return true }
        // git plumbing / internal metadata is tooling, not source authoring.
        if t.contains("/.git/") || t.hasPrefix(".git/") { return true }
        return false
    }

    /// Whether a write target names one concrete file — the precondition for locking it. Anything
    /// the shell would still expand (a `$VAR`, a command substitution, a glob, `~`) names a set we
    /// can't resolve without running it, so it can't be arbitrated and is denied instead.
    static func isNameable(_ rawTarget: String) -> Bool {
        let t = rawTarget.trimmingCharacters(in: CharacterSet(charactersIn: " \t'\""))
        guard !t.isEmpty else { return false }
        if t.hasPrefix("~") { return false }
        return !t.contains(where: { "$`*?[".contains($0) })
    }

    /// Whether a tokenized command carries an in-place flag whose letter is `letter` — matches a
    /// bundled short flag (`-i`, `-pi`, `-i.bak`) as well as the long `--in-place` form.
    private static func hasInPlaceFlag(_ tokens: [String], letter: Character) -> Bool {
        for t in tokens {
            if t == "--in-place" || t.hasPrefix("--in-place=") { return true }
            guard t.hasPrefix("-"), !t.hasPrefix("--") else { continue }
            // A short-flag cluster like `-i`, `-i.bak`, `-pi`, `-ne` — the in-place letter counts
            // even when bundled with other single-letter flags before an optional `.suffix`.
            let body = t.dropFirst()
            let flagLetters = body.prefix(while: { $0 != "." })
            if flagLetters.contains(letter) { return true }
        }
        return false
    }

    /// The basename of a command word (`/usr/bin/sed` → `sed`), lowercased.
    private static func commandBasename(_ word: String) -> String {
        (word as NSString).lastPathComponent.lowercased()
    }

    private static func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items where seen.insert(item).inserted { out.append(item) }
        return out
    }

    private static func denialMessage(culprit: String) -> String {
        "Blocked: `\(culprit)` mutates a file in the workspace, but its target isn't a path Nucleic "
            + "can name before the command runs, so the file can't be locked against other agents. "
            + "Either name the file explicitly in the command, or use the structured edit tool "
            + "(Edit/Write, an apply_patch whose envelope is inline, or the ACP edit). Writes to a "
            + "*named* file are fine however you make them — a redirect, `sed -i`, `cp`, an "
            + "apply_patch envelope — they all take the same locks an edit does. For scratch "
            + "output, write to /tmp or /dev/null."
    }
}

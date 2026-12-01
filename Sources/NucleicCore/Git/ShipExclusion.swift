import Foundation
import HydrangeaCore

/// What autoship keeps out of the branches it lands: files an agent left in its checkout that are
/// not source — build output, OS and editor litter, logs, local secrets, oversized binaries.
///
/// `GeneratedOutputGuard` already leaves wholly-untracked generated *directories* out of every
/// commit Nucleic makes. That guard is shared with the Hydrangea snapshotter, so it may only skip
/// what is regenerable — a transfer that dropped an untracked `.env` would lose it. Autoship can be
/// stricter, because what it leaves out stays on disk in the chat's checkout, uncommitted: this
/// list is applied only when autoship (or a worker handing back) commits and lands the branch, and
/// only to files the branch would *add* to its target; a file the target already tracks ships like
/// any other edit. What the landing keeps out is removed from the branch's commit even when the agent
/// had committed it itself; it stays on disk, uncommitted. A manual Integrate does not apply this list
/// (it lands what the branch holds); a key or a credential the branch adds never lands through
/// autoship, whatever signal says otherwise.
///
/// A listed file is KEPT (it lands) only when the only reason it is listed is its NAME (a name
/// rule: `names`, an extension, a `~` suffix, `.env.<suffix>`) and the repository says it belongs;
/// `landingKeptOut` (the one decision the landing, the "anything to ship?" gate and the push gate all
/// use) honours two signals: a file the target has EVER tracked (its history holds a commit that
/// touched that exact path: a trunk that lost a fixture, and the branch restores it) and a file a
/// `.gitignore` re-include rule (`!pattern`) names, provided that `.gitignore` is itself part of
/// the tree (it is tracked, or git would stage it: not a `.gitignore` that is ignored). A file under a
/// generated-output folder (`node_modules`, `.build`, a folder with a `CACHEDIR.TAG`, ...) and a file
/// over `maxFileBytes` without LFS are never relaxed by either signal. Neither relaxes a key or
/// credential name (`isCredentialName`, compared by the Mac's own letter folding): those are kept out
/// whatever the history or the ignore files say. A `!` rule cannot help a file inside a folder that
/// is itself ignored (git does not re-include below an ignored folder), so such a file stays out
/// unless the history covers it. Anything on the list that no signal covers is removed.
///
/// Stated limits of the two signals. The history is read along the trunk's first-parent line, so a path the trunk had
/// only before it was fast-forwarded onto a branch that had merged it can be missed (it is then kept out). The trunk is
/// named by the short name the caller passes, so a tag of the same name could be read instead. A file whose name begins
/// with `:` can be kept only by the history signal (`check-ignore` reads every name it is given as a pathspec, so such a
/// name is never sent to it). A repository whose `info/grafts` path (as the profiled `rev-parse` of the app's runner
/// reports it: the real common git folder, also from a linked worktree) holds anything gets no history signal at all.
/// Plain git honours an `info/grafts` file, and such a file can invent a parent for any commit; but a profiled call of
/// the app's runner never reads the repository's `info/grafts` (it gives git its own `info` folder: see
/// `HostGitLocationResolver.swift` and `HostGitReadRepository.swift`), so the walk through the runner is not fooled
/// today (measured, and pinned by `aGraftCannotFakeTheTrunksHistory`). The check is a second line of defence in case the
/// profile ever changes; it cannot be bypassed by an environment switch (`GIT_GRAFT_FILE` is removed from every call).
/// The walk also runs with `core.commitGraph` off, so a forged commit-graph file cannot invent a parent either (a
/// defence by reading, not tested). A `shallow` boundary file only cuts parents and an alternates file only adds objects
/// whose ids already fix their content, so neither can add history and neither is guarded.
enum ShipExclusion {
    /// A new file larger than this is kept out unless Git LFS stores it. GitHub warns at 50 MB and
    /// refuses 100 MB, and nothing an agent legitimately writes as source comes near either.
    static let maxFileBytes: UInt64 = 50 * 1024 * 1024

    /// OS litter and credential files that never belong in a shared history.
    static let names: Set<String> = [
        ".DS_Store", "Thumbs.db", "ehthumbs.db", "desktop.ini", ".netrc",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
    ]
    /// Compiled objects, editor swap files, logs, and private-key containers.
    static let extensions: Set<String> = [
        "pyc", "pyo", "o", "class", "swp", "swo", "log", "pem", "p12", "pfx",
    ]
    /// `.env.<suffix>` files that are meant to be committed: the checked-in template, not the values.
    private static let envTemplateSuffixes: Set<String> = [
        "example", "sample", "template", "dist", "defaults",
    ]

    /// Whether `path`'s name alone marks it unshippable — no filesystem access.
    static func excludedByName(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last else { return false }
        if components.dropLast().contains(where: GeneratedOutputGuard.directoryNames.contains) {
            return true
        }
        if names.contains(name) || name.hasSuffix("~") { return true }
        if name == ".env" { return true }
        if name.hasPrefix(".env.") {
            return !envTemplateSuffixes.contains(String(name.dropFirst(".env.".count)).lowercased())
        }
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && extensions.contains(ext)
    }

    /// The subset of `paths` (relative to `root`) autoship keeps out: by name, by sitting under a
    /// generated-output directory (`GeneratedOutputGuard`'s rules, which can need the filesystem —
    /// a `CACHEDIR.TAG` marker, a .NET project beside `bin`/`obj`), or by size. Paths that no
    /// longer exist on disk are judged by name only.
    static func unshippable(_ paths: [String], in root: String, git: GitRunner) async -> [String] {
        let rootURL = URL(fileURLWithPath: root)
        var generatedDirectory: [String: Bool] = [:]
        func underGeneratedDirectory(_ path: String) -> Bool {
            var components = path.split(separator: "/").map(String.init)
            components.removeLast()
            var prefix = ""
            for component in components {
                prefix = prefix.isEmpty ? component : prefix + "/" + component
                let hit = generatedDirectory[prefix] ?? GeneratedOutputGuard.isGeneratedDirectory(
                    rootURL.appendingPathComponent(prefix))
                generatedDirectory[prefix] = hit
                if hit { return true }
            }
            return false
        }

        var excluded: [String] = []
        for path in paths {
            if excludedByName(path) || underGeneratedDirectory(path) {
                excluded.append(path)
                continue
            }
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: rootURL.appendingPathComponent(path).path)
            guard let size = (attributes?[.size] as? NSNumber)?.uint64Value, size > maxFileBytes
            else { continue }
            // An LFS-tracked file commits as a small pointer; the size is the point of LFS.
            let filter = try? await git.run(["check-attr", "filter", "--", path], in: root)
            if filter?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(": lfs") == true {
                continue
            }
            excluded.append(path)
        }
        return excluded
    }

    // MARK: What a landing relaxes

    /// The fold keys (`HostPathBytes.apfsFoldKey`) of the names `isCredentialName` takes whole, of the template suffixes
    /// that exempt a `.env.<suffix>` name, and of the extensions of a private-key container.
    private static let credentialNameKeys: Set<HostPathBytes.PathKey> = Set(
        [".netrc", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".env"].map { HostPathBytes.apfsFoldKey($0) })
    private static let envTemplateSuffixKeys: Set<HostPathBytes.PathKey> = Set(
        envTemplateSuffixes.map { HostPathBytes.apfsFoldKey($0) })
    private static let credentialExtensionKeys: Set<HostPathBytes.PathKey> = Set(
        ["pem", "p12", "pfx"].map { HostPathBytes.apfsFoldKey($0) })

    /// Whether `path` names a key or a credential file: the paths no signal ever relaxes. The last component, compared by
    /// the Mac's own letter folding (`HostPathBytes.apfsFoldKey`, the key that says two names are one file on a default
    /// volume: `ID_RSA`, and `id_r\u{17F}a` with the letter long s, are the key `id_rsa`; plain `lowercased()` missed the
    /// second). Stricter than `excludedByName`, whose name list is case-sensitive; this widens only what is never relaxed,
    /// never what is kept out: `.netrc`, `id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519`; `.env`; `.env.<suffix>` with a
    /// suffix that is not a checked-in template (`envTemplateSuffixes`, compared folded too); an extension of `pem`,
    /// `p12` or `pfx` (a name that is only `.pem` counts). The tests run on the folded bytes, not on characters, so a
    /// combining mark after a dot is not read as part of the dot.
    ///
    /// Example: `isCredentialName("config/.ENV.local")` and `isCredentialName("keys/ID_RSA")` and
    /// `isCredentialName("a/b/cert.PEM")` are true; `isCredentialName(".env.example")` and `isCredentialName("run.log")` are
    /// false.
    static func isCredentialName(_ path: String) -> Bool {
        guard let last = path.split(separator: "/").last else { return false }
        let folded = HostPathBytes.apfsFoldKey(String(last)).bytes
        if credentialNameKeys.contains(HostPathBytes.PathKey(bytes: folded)) { return true }
        let envPrefix = Array(".env.".utf8)
        if folded.starts(with: envPrefix) {
            return !envTemplateSuffixKeys.contains(HostPathBytes.PathKey(bytes: Array(folded.dropFirst(envPrefix.count))))
        }
        guard let dot = folded.lastIndex(of: 0x2E) else { return false }
        return credentialExtensionKeys.contains(HostPathBytes.PathKey(bytes: Array(folded[(dot + 1)...])))
    }

    /// How many paths one `git log` asks about, and how many bytes of pathspec arguments it carries: a long candidate list
    /// is asked in chunks, never cut. 200 paths of at most 64 KiB together stay far below the argument ceiling
    /// (`GitRunner.maxArguments`); a single path longer than the byte bound goes alone.
    private static let historyChunkPaths = 200
    private static let historyChunkBytes = 64 * 1024
    /// ONE time limit for the whole history signal, however many chunks: 30 s of wall clock from the first call (each call
    /// gets what is left). A walk of one chunk costs about as much as one `rev-list` for a path never tracked (the whole
    /// history of the target is read once per chunk, not once per path), and the landing holds the repository's index lock
    /// meanwhile; past the limit the rest are not relaxed.
    private static let historyTimeBudget: TimeInterval = 30
    /// The most standard output one chunk may print (a name once per commit that touched it); past it the chunk's call
    /// throws and its candidates are not relaxed.
    private static let historyOutputLimit = 8 << 20
    /// The longest `check-ignore` may go without progress; past it nothing is relaxed. The same bound for the `rev-parse`
    /// that finds the graft file and for the `check-attr` of `isOversizedWithoutLFS`.
    private static let ignoreQueryTimeout: TimeInterval = 10

    /// `paths` cut into the chunks one `git log` is asked: at most `historyChunkPaths` paths and about `historyChunkBytes`
    /// bytes of `:(literal)<path>` arguments each, in the order given, every path in exactly one chunk.
    private static func historyChunks(_ paths: [String]) -> [[String]] {
        var chunks: [[String]] = []
        var current: [String] = []
        var bytes = 0
        for path in paths {
            let size = ":(literal)".utf8.count + path.utf8.count + 1
            if !current.isEmpty, current.count >= historyChunkPaths || bytes + size > historyChunkBytes {
                chunks.append(current)
                current = []
                bytes = 0
            }
            current.append(path)
            bytes += size
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// The subset of `paths` the target's history has tracked: a file the target once tracked. Read-only, one history walk
    /// per chunk of candidates (no cap on how many candidates there are): `git log --no-renames --format= --name-only -z
    /// --first-parent --diff-merges=first-parent --end-of-options <target> -- :(literal)<p1> :(literal)<p2> ...`, run by
    /// `git.runBytes` (the app's runner; `log` is a read for the hardened profile) in `root` with `env` (the landing's
    /// checked index; the walk reads no index). A candidate counts only when a name the walk printed equals it EXACTLY, byte
    /// for byte: the paths are asked with a pathspec, which also matches the files below a directory of that name, and
    /// those print as longer paths (a directory the target once tracked under the name does not make the file tracked).
    /// `:(literal)` takes the path whole (glob characters, spaces, a leading dash, a name in any script are ordinary
    /// characters; the runner refuses the global `--literal-pathspecs`, so the magic is per pathspec, as
    /// `GeneratedOutputGuard` does). `-z` prints each name raw, NUL-terminated; `--no-renames` makes a rename two plain
    /// additions and deletions, so both spellings print.
    ///
    /// Why the first-parent form: by default a merge commit prints no name (git simplifies it away when a parent has the
    /// same content), so a path that entered the target ONLY through a true merge commit (a conflict resolution, an evil
    /// merge, a file brought by a merge of a branch whose own commits are not walked) would not print. `--first-parent`
    /// walks the target's own line, one commit per step, and `--diff-merges=first-parent` shows each merge as the
    /// difference from its first parent, so everything a merge brought into the target prints at the merge. What it leaves
    /// out is a path that existed only on a side branch and never reached the target's tree: that path was not tracked by
    /// the target. A linear target (the trunk's own landings are single-parent squash commits) is unaffected. (Measured
    /// on git 2.47.3: the default prints nothing for a file added only in a merge commit; this form, `-m --first-parent`
    /// and, over the whole history, `-c` print it.)
    ///
    /// Time and failure: one limit for the whole signal (`historyTimeBudget`, wall clock from the first call; each chunk is
    /// given what is left). The candidates are asked in chunks (`historyChunks`), in order. A chunk that throws (a
    /// time-out, the output limit, a refusal), exits non-zero, or comes after the budget or a cancellation ends the signal:
    /// what earlier chunks found stays, nothing later is relaxed (kept out, as before; never an error). A `target` that is
    /// empty or starts with `-` asks nothing. A shallow clone shows a truncated history.
    ///
    /// A history git itself can be told to rewrite is not read: when anything exists at the repository's `info/grafts`
    /// path (`graftFileMayExist`: a file of any size, a link, a folder; or the path cannot be found) nothing is asked and
    /// nothing is relaxed. The runner removes `GIT_GRAFT_FILE` from every call (it is among the keys the hardening never
    /// lets through), so the variable cannot switch the file off for this one call; the file itself is what is looked for.
    /// The `log` call also passes `-c core.commitGraph=false` (a key the runner lets a caller set), so a commit-graph file
    /// an agent forged is never read for parents.
    static func everTrackedByTarget(
        _ paths: [String], in root: String, target: String, git: GitRunner, env: [String: String]
    ) async -> Set<HostPathBytes.PathKey> {
        guard !paths.isEmpty, !target.isEmpty, !HostPathBytes.startsWithDash(target) else { return [] }
        if await graftFileMayExist(in: root, git: git) { return [] }
        let asked = Set(paths.map { HostPathBytes.PathKey($0) })
        var tracked: Set<HostPathBytes.PathKey> = []
        let deadline = Date().addingTimeInterval(historyTimeBudget)
        for chunk in historyChunks(paths) {
            if Task.isCancelled { break }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            guard let result = try? await git.runBytes(
                ["-c", "core.commitGraph=false",
                 "log", "--no-renames", "--format=", "--name-only", "-z", "--first-parent", "--diff-merges=first-parent",
                 "--end-of-options", target, "--"] + chunk.map { ":(literal)" + $0 },
                in: root, env: env, timeout: remaining, outputLimit: historyOutputLimit),
                result.ok
            else { break }
            for name in HostPathBytes.splitAtNUL(result.stdout) {
                let key = HostPathBytes.PathKey(bytes: name)
                if asked.contains(key) { tracked.insert(key) }
            }
        }
        return tracked
    }

    /// Whether anything exists at the repository's `info/grafts` path, looked at WITHOUT following a link and without
    /// opening it (`lstat`): a file of any size, a link (even a dangling one), a folder, a FIFO. One read through the same
    /// runner finds the path: `git rev-parse --path-format=absolute --git-common-dir --git-path info/grafts`, which prints
    /// the COMMON git folder (the one a linked worktree shares) and the graft path in it, two absolute lines. True also
    /// when the answer is not usable: the call fails or times out, the output is not exactly those two lines (a name with
    /// a line feed splits into more), the first is not absolute, the second is not the first plus `/info/grafts`, or
    /// `lstat` fails for any reason but "no such file". The caller then asks no history.
    ///
    /// Why it is there: plain git honours `info/grafts` (a line can give any commit a parent of the writer's choice), but
    /// a profiled call of the app's runner never reads the repository's `info/grafts`: the runner gives git its own `info`
    /// folder (`HostGitLocationResolver.swift` says so, and `HostGitReadRepository.swift` builds that folder with only the
    /// copied names). So a graft file cannot fool the walk through the runner today (`aGraftCannotFakeTheTrunksHistory`
    /// pins that), and this check is a second line of defence in case the profile ever starts to expose the file. The
    /// check itself IS reachable: measured through the runner, the `rev-parse` prints the REAL common git folder and its
    /// `info/grafts` (from the main work tree and from a linked worktree alike), so a graft file in the real repository
    /// makes this answer true and the history signal is skipped.
    private static func graftFileMayExist(in root: String, git: GitRunner) async -> Bool {
        guard let result = try? await git.runBytes(
            ["rev-parse", "--path-format=absolute", "--git-common-dir", "--git-path", "info/grafts"],
            in: root, env: [:], timeout: ignoreQueryTimeout, outputLimit: 64 * 1024),
            result.ok, let text = HostPathBytes.validUTF8(Array(result.stdout))
        else { return true }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count == 3, lines[2].isEmpty, lines[0].hasPrefix("/"), lines[1] == lines[0] + "/info/grafts"
        else { return true }
        var status = stat()
        if lstat(lines[1], &status) == 0 { return true }
        return errno != ENOENT
    }

    /// The subset of `paths` whose last matching ignore rule is a negation (`!pattern`) written in a `.gitignore` that is
    /// itself part of the tree: the repository says "this is meant to be tracked", where the diff can show it. Two read-only
    /// processes at most, each over all the names that may be sent:
    ///
    /// 1. `git check-ignore -v -n -z --no-index --stdin`, the names fed NUL-separated on standard input (`-z` is accepted by
    ///    git only with `--stdin`; one NUL-terminated record each, so no argv limit and a name with a line feed is read
    ///    whole). `--stdin` reads each name as a PATHSPEC and has no literal mode (`:(literal)`, `--literal-pathspecs` and
    ///    `GIT_LITERAL_PATHSPECS` are all refused), so a name whose FIRST BYTE is `:` is never sent: `:/x.log`,
    ///    `:(top)x.log` and even `:x.log` are read as `x.log` and would borrow a rule meant for that file, and `:(bogus)x`,
    ///    `:!x`, `:^x` and `:(literal)x` make the whole call exit 128, which would drop every other file of the batch. Such
    ///    a name is left out of the question (the first BYTE: a combining mark after the colon does not hide it) and can be
    ///    relaxed only by the history, which asks literally. (Measured on git 2.47.3: no other leading form misreads a name;
    ///    a leading `-`, a space, glob characters, a backslash, a name with a line feed and a name in any script are taken
    ///    whole. An empty name makes git exit 128, a name with a trailing slash matches no rule, and `./` and `..` names
    ///    cannot be in a diff, so none of them can reach this call.) `-v -n -z` prints four NUL-terminated fields per path, `<source>
    ///    <line> <pattern> <path>`, with the first three empty for a path no rule matches; `--no-index` judges tracked paths
    ///    by the rules as well. Exit 0 and 1 are answers; any other status, a throw, a time-out, or output that is not whole
    ///    records relaxes nothing. A path is a candidate only when its record's pattern starts with `!` and its source is a
    ///    RELATIVE path without a `..` component, outside `.git`, whose last component is `.gitignore`: `.git/info/exclude`
    ///    and a global excludes file (an absolute path) never count, no match at all does not count, a positive rule does
    ///    not count, and a negation git cannot honour (a parent directory is excluded) comes back as the directory's rule,
    ///    not the `!` line. Records are matched to the input by bytes.
    /// 2. `git check-ignore -z --stdin` WITHOUT `--no-index`, same runner, environment (index) and time bound, asked about
    ///    the distinct source files of the candidates. Without `--no-index` git prints only the paths it reports ignored, and
    ///    never a tracked one (a path in the index is not subject to ignore rules): a TRACKED `.gitignore` always counts,
    ///    even one that lists itself; an untracked one that no rule ignores counts (the landing's `add -A` stages it, so it
    ///    shows in the diff); an untracked one that is ignored (a `.gitignore` that lists itself, or one `info/exclude`
    ///    hides) is read by git for the rule but never staged, so its rule does not count: every candidate whose source
    ///    is reported ignored is dropped. Exit 0 and 1 are answers; any other status, a throw or a time-out relaxes nothing.
    ///
    /// The ignore files are read from the work tree, so an uncommitted `.gitignore` edit counts; the landing stages it.
    /// A source that begins with `:` cannot occur: a rule's source is a `.gitignore` in a folder above the path asked, and
    /// no path that begins with `:` is asked, so the second query is never given one.
    static func reincludedByNegation(
        _ paths: [String], in root: String, git: GitRunner, env: [String: String]
    ) async -> Set<HostPathBytes.PathKey> {
        // The names that may be sent: none that begins with the byte `:` (pathspec magic; see the first query above).
        let paths = paths.filter { $0.utf8.first != UInt8(ascii: ":") }
        guard !paths.isEmpty else { return [] }
        var input = Data()
        for path in paths {
            input.append(contentsOf: path.utf8)
            input.append(0)
        }
        let stdin = input
        guard let result = try? await git.runStreamingInput(
            ["check-ignore", "-v", "-n", "-z", "--no-index", "--stdin"],
            in: root, env: env, timeout: ignoreQueryTimeout, outputLimit: 32 << 20,
            produce: { sink in try await sink.write(stdin) }),
            result.status == 0 || result.status == 1
        else { return [] }
        let fields = HostPathBytes.splitAtNUL(Array(result.stdout.utf8))
        guard fields.count % 4 == 0 else { return [] }
        let asked = Set(paths.map { HostPathBytes.PathKey($0) })
        var candidates: [(path: HostPathBytes.PathKey, source: HostPathBytes.PathKey)] = []
        var index = 0
        while index + 3 < fields.count {
            let source = fields[index]
            let pattern = fields[index + 2]
            let path = HostPathBytes.PathKey(bytes: fields[index + 3])
            index += 4
            guard pattern.first == 0x21, asked.contains(path), Self.isTreeGitignore(source) else { continue }
            candidates.append((path, HostPathBytes.PathKey(bytes: source)))
        }
        guard !candidates.isEmpty else { return [] }
        // The second question: is each source file part of the tree? (An ignored, untracked `.gitignore` is not.)
        guard let ignoredSources = await ignoredPaths(
            Set(candidates.map { $0.source }).sorted().map { $0.bytes }, in: root, git: git, env: env)
        else { return [] }
        return Set(candidates.filter { !ignoredSources.contains($0.source) }.map { $0.path })
    }

    /// The subset of `names` (paths as bytes) that `git check-ignore -z --stdin` (no `--no-index`) reports ignored: the
    /// names NUL-separated on standard input, the printed names NUL-separated back. nil when the answer is not usable
    /// (a status other than 0 and 1, a throw, a time-out): the caller relaxes nothing then.
    private static func ignoredPaths(
        _ names: [[UInt8]], in root: String, git: GitRunner, env: [String: String]
    ) async -> Set<HostPathBytes.PathKey>? {
        var input = Data()
        for name in names {
            input.append(contentsOf: name)
            input.append(0)
        }
        let stdin = input
        guard let result = try? await git.runStreamingInput(
            ["check-ignore", "-z", "--stdin"],
            in: root, env: env, timeout: ignoreQueryTimeout, outputLimit: 32 << 20,
            produce: { sink in try await sink.write(stdin) }),
            result.status == 0 || result.status == 1
        else { return nil }
        return Set(HostPathBytes.splitAtNUL(Array(result.stdout.utf8)).map { HostPathBytes.PathKey(bytes: $0) })
    }

    /// Whether a `check-ignore -v` source names a `.gitignore` inside the work tree: relative, no `..`, not under `.git`,
    /// last component `.gitignore`. (`.git/info/exclude`, a global excludes file and an empty source are not.)
    private static func isTreeGitignore(_ source: [UInt8]) -> Bool {
        guard let text = HostPathBytes.validUTF8(source), !text.isEmpty, !text.hasPrefix("/") else { return false }
        let components = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let last = components.last, HostPathBytes.same(last, ".gitignore"),
              !components.contains(where: { HostPathBytes.same($0, "..") }),
              !HostPathBytes.same(components[0], ".git")
        else { return false }
        return true
    }

    /// Whether `path` lies below a generated-output folder: any of its folders is one by `GeneratedOutputGuard`'s rules (a
    /// name such as `node_modules` or `.build`, a `CACHEDIR.TAG` marker, a .NET project beside `bin`/`obj`). The folder
    /// half of `unshippable`, which this mirrors without changing it; a path that no longer exists is judged by the folder
    /// names alone.
    private static func underGeneratedFolder(_ path: String, in root: String) -> Bool {
        let rootURL = URL(fileURLWithPath: root)
        var prefix = ""
        for component in path.split(separator: "/").map(String.init).dropLast() {
            prefix = prefix.isEmpty ? component : prefix + "/" + component
            if GeneratedOutputGuard.isGeneratedDirectory(rootURL.appendingPathComponent(prefix)) { return true }
        }
        return false
    }

    /// Whether `path` is over `maxFileBytes` and not stored by Git LFS: the size half of `unshippable`, which this mirrors
    /// without changing it (a name rule decides first there and never looks at the size; a file that a name rule lists AND
    /// that is too large for GitHub must not be relaxed either). The `check-attr` has its own time limit
    /// (`ignoreQueryTimeout`, 10 s, like the other reads here); a failed or timed-out `check-attr` counts as "not LFS", so
    /// the file stays out.
    private static func isOversizedWithoutLFS(_ path: String, in root: String, git: GitRunner) async -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: URL(fileURLWithPath: root).appendingPathComponent(path).path)
        guard let size = (attributes?[.size] as? NSNumber)?.uint64Value, size > maxFileBytes else { return false }
        let filter = try? await git.run(["check-attr", "filter", "--", path], in: root, timeout: ignoreQueryTimeout)
        return filter?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(": lfs") != true
    }

    /// The subset of `excluded` (what `unshippable` listed) that a signal may relax: a file whose ONLY reason for being on
    /// the list is its NAME. `unshippable` lists a path for one of three reasons: a name rule (`excludedByName` on the last
    /// component: a listed name, a `~` suffix, `.env`, `.env.<suffix>`, a listed extension), a generated-output folder
    /// above it (`excludedByName` also reads the folder names; `GeneratedOutputGuard` also reads the file system), or its
    /// size. So a path is relaxable when the last component ALONE is rejected by `excludedByName` (a one-component path
    /// has no folders for it to read), no folder above is generated-output (`underGeneratedFolder`), and it is not
    /// oversized without LFS (`isOversizedWithoutLFS`), and it is not a key or credential name. Everything else, kept out
    /// for any other reason, stays out whatever a `!` rule or the history says.
    private static func relaxableByName(_ excluded: [String], in root: String, git: GitRunner) async -> [String] {
        var relaxable: [String] = []
        for path in excluded {
            guard !isCredentialName(path), let name = path.split(separator: "/").last,
                  excludedByName(String(name)), !underGeneratedFolder(path, in: root)
            else { continue }
            if await isOversizedWithoutLFS(path, in: root, git: git) { continue }
            relaxable.append(path)
        }
        return relaxable
    }

    /// What a landing keeps out of `paths`: `unshippable(paths)` minus what the repository says belongs, plus every path
    /// whose name `isCredentialName` accepts in any letter case, even one `unshippable` did not list (`excludedByName` is
    /// case-sensitive: `.ENV`, `ID_RSA` and `x.PEM` are the same files as their lowercase spellings on a case-insensitive
    /// volume). Only a path kept out for its NAME alone can be relaxed (`relaxableByName`: not one under a generated-output
    /// folder, not an oversized one, never a key or credential name); those are relaxed when a `.gitignore` that is part of
    /// the tree re-includes them (`reincludedByNegation`) or when `target`'s history has tracked the exact path
    /// (`everTrackedByTarget`, asked only for what the first did not relax, however many there are). Every query fails
    /// safe: a failure keeps the file out, as before. `target` is the already-checked operand (a ref or a commit id; empty
    /// asks no history). One function for the landing (`finalizeForShip`), the "anything to ship?" gate (`shippableFiles`,
    /// which passes every unmerged file: only what `unshippable` lists is ever asked about) and the push gate
    /// (`hasUnpushedWork`, with the fork point as `target`), so the three agree.
    ///
    /// Example: with `main` having tracked `fixtures/hooks.log` once, `landingKeptOut(["fixtures/hooks.log", "run.log"], …)`
    /// is `["run.log"]`; with `.env` in place of the fixture it is both.
    static func landingKeptOut(
        _ paths: [String], in root: String, target: String, git: GitRunner, env: [String: String]
    ) async -> [String] {
        let excluded = await unshippable(paths, in: root, git: git)
        // Every candidate the list rejects, and every credential name whatever its letter case, in the order given.
        let excludedKeys = Set(excluded.map { HostPathBytes.PathKey($0) })
        let candidates = paths.filter { excludedKeys.contains(HostPathBytes.PathKey($0)) || isCredentialName($0) }
        let relaxable = await relaxableByName(excluded, in: root, git: git)
        guard !relaxable.isEmpty else { return candidates }
        let reincluded = await reincludedByNegation(relaxable, in: root, git: git, env: env)
        let undecided = relaxable.filter { !reincluded.contains(HostPathBytes.PathKey($0)) }
        let tracked = await everTrackedByTarget(undecided, in: root, target: target, git: git, env: env)
        let relaxed = reincluded.union(tracked)
        return candidates.filter { !relaxed.contains(HostPathBytes.PathKey($0)) }
    }
}

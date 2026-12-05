import Foundation

/// One configured git remote, as `git remote -v` reports it.
///
/// `pushURL` differs from `fetchURL` only when the repo has an explicit `remote.<name>.pushurl`
/// (the fork-with-a-read-only-mirror setup). Nucleic displays that split but doesn't edit it —
/// see ``GitRemoteManager``.
public struct GitRemote: Sendable, Equatable, Hashable, Identifiable {
    public let name: String
    public let fetchURL: String
    public let pushURL: String

    public init(name: String, fetchURL: String, pushURL: String? = nil) {
        self.name = name
        self.fetchURL = fetchURL
        self.pushURL = pushURL ?? fetchURL
    }

    public var id: String { name }

    /// True when this remote pushes somewhere other than where it fetches.
    public var hasSeparatePushURL: Bool { pushURL != fetchURL }
}

/// Reads and edits a repository's remotes — the "manage upstreams" surface behind Project
/// Settings ▸ Remotes.
///
/// Split the way `ProjectCloner` is: the parse and the input rules are `static` and pure so they
/// are unit-testable without a repo on disk; the mutations are instance methods over `GitRunner`.
///
/// Credentials need no plumbing here. ``GitCredentialPolicy/classify(_:)`` already routes `fetch`
/// to `.transport` (so `GitRunner`'s default `.managed` policy splices the Managed Git key in) and
/// leaves `remote add`/`rename`/`set-url`/`remove` local, since those only rewrite `.git/config`.
public struct GitRemoteManager: Sendable {
    private let git: GitRunner

    public init(git: GitRunner = GitRunner()) {
        self.git = git
    }

    // MARK: - Parsing (pure)

    /// Parse `git remote -v` output.
    ///
    /// The format is one tab-separated `name<TAB>url (fetch)` line followed by a matching
    /// `(push)` line per remote. Order is git's own (alphabetical), and is preserved.
    /// A line that doesn't match the shape is skipped rather than aborting the parse — a stray
    /// warning on stdout shouldn't blank the whole list.
    ///
    /// The split is on the tab and the *trailing* ` (fetch)`/` (push)` marker specifically, not on
    /// whitespace generally: a remote can be a local path, and a local path can contain spaces.
    public static func parse(remoteVerbose output: String) -> [GitRemote] {
        var order: [String] = []
        var fetch: [String: String] = [:]
        var push: [String: String] = [:]

        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let name = String(line[line.startIndex..<tab])
            var rest = String(line[line.index(after: tab)...])
                .trimmingCharacters(in: .whitespaces)
            let kind: String
            if rest.hasSuffix("(fetch)") {
                kind = "fetch"
                rest.removeLast("(fetch)".count)
            } else if rest.hasSuffix("(push)") {
                kind = "push"
                rest.removeLast("(push)".count)
            } else {
                continue
            }
            let url = rest.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !url.isEmpty else { continue }
            if !order.contains(name) { order.append(name) }
            if kind == "fetch" { fetch[name] = url } else { push[name] = url }
        }

        return order.compactMap { name in
            // A remote with only a push line (possible with a hand-edited config) still deserves
            // a row; fall back to whichever URL we have.
            guard let url = fetch[name] ?? push[name] else { return nil }
            return GitRemote(name: name, fetchURL: url, pushURL: push[name] ?? url)
        }
    }

    // MARK: - Validation (pure)

    /// Why `name` is unusable as a remote name, or `nil` if it's fine.
    ///
    /// This is a security control, not cosmetics: the name goes straight into a `git` argv, so a
    /// value starting with `-` would be parsed as an option rather than a name. The rest mirrors
    /// git's own ref rules, so a name we accept is one `git remote add` will accept too.
    public static func validateName(_ name: String) -> String? {
        if name.isEmpty { return "Enter a name." }
        if name.hasPrefix("-") { return "A name can’t start with “-”." }
        if name.contains(where: { $0.isWhitespace || $0.unicodeScalars.contains(where: { $0.value < 0x20 }) }) {
            return "A name can’t contain spaces."
        }
        if name.contains("..") { return "A name can’t contain “..”." }
        if name.hasSuffix(".lock") { return "A name can’t end with “.lock”." }
        if name.hasPrefix(".") || name.hasSuffix(".") { return "A name can’t start or end with “.”." }
        if name.hasPrefix("/") || name.hasSuffix("/") { return "A name can’t start or end with “/”." }
        let forbidden: Set<Character> = ["~", "^", ":", "?", "*", "[", "\\"]
        if let bad = name.first(where: { forbidden.contains($0) }) {
            return "A name can’t contain “\(bad)”."
        }
        return nil
    }

    /// Why `url` is unusable as a remote URL, or `nil` if it's fine.
    ///
    /// Deliberately permissive about *shape* — git accepts https, ssh, scp-style, `file://`, and
    /// bare local paths (which may contain spaces), and guessing at a URL grammar would reject
    /// valid setups. What it does enforce is the argv-safety rule: nothing git would read as an
    /// option. Arguments are passed as an array, never through a shell, so a space is harmless.
    public static func validateURL(_ url: String) -> String? {
        if url.isEmpty { return "Enter a URL." }
        if url.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a URL." }
        if url.hasPrefix("-") { return "A URL can’t start with “-”." }
        if url.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "A URL can’t contain control characters."
        }
        return nil
    }

    // MARK: - Reading

    /// Every remote configured in `root`, in git's order. Empty when the path isn't a repo or
    /// git fails — this feeds a settings list, where an error banner is the caller's job.
    ///
    /// H3 round 6e (finding D, wiring step): the listing runs under the app-owned profile (a repository's `include.path`
    /// no longer reaches it). A remote whose fetch or push URL `validateURL` refuses is not listed as a usable remote:
    /// `GitRemote` has no way to carry an entry without its value, so it is dropped and one log line names the remote
    /// (escaped and bounded), never its URL.
    public func list(in root: String) async -> [GitRemote] {
        guard let out = try? await git.checked(["remote", "-v"], in: root, timeout: 30) else {
            return []
        }
        return Self.parse(remoteVerbose: out).filter { remote in
            guard Self.validateURL(remote.fetchURL) != nil || Self.validateURL(remote.pushURL) != nil else { return true }
            HostGitNotices.log(
                "hostgit.remote.unlisted remote=\(HostGitRefusal.shownName(remote.name)) reason=url-refused",
                dedupeKey: nil)
            return false
        }
    }

    // MARK: - Mutation

    /// `git remote add`. Throws if `name` is already taken.
    public func add(name: String, url: String, in root: String) async throws {
        try validate(name: name, url: url)
        try await git.checked(["remote", "add", name, url], in: root, timeout: 30)
    }

    /// `git remote rename`. Also rewrites the remote-tracking refs and any branch that tracked it.
    public func rename(_ old: String, to new: String, in root: String) async throws {
        try validate(name: old)
        try validate(name: new)
        try await git.checked(["remote", "rename", old, new], in: root, timeout: 60)
    }

    /// `git remote set-url` — repoints the fetch URL (and the push URL, unless a separate
    /// `pushurl` is configured).
    public func setURL(_ name: String, url: String, in root: String) async throws {
        try validate(name: name, url: url)
        try await git.checked(["remote", "set-url", name, url], in: root, timeout: 30)
    }

    /// `git remote remove`. Drops the remote's tracking refs with it.
    public func remove(_ name: String, in root: String) async throws {
        try validate(name: name)
        try await git.checked(["remote", "remove", name], in: root, timeout: 30)
    }

    /// `git fetch --prune <name>` — the one network operation here, so it carries the full
    /// network timeout the other transport call sites use rather than the short local one.
    @discardableResult
    public func fetch(_ name: String, prune: Bool = true, in root: String) async throws -> String {
        try validate(name: name)
        var args = ["fetch"]
        if prune { args.append("--prune") }
        args.append(name)
        let result = try await git.run(args, in: root, timeout: GitRunner.defaultTimeout)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "),
                status: result.status,
                // git reports fetch progress on stderr, so a failure's explanation is there.
                stderr: result.stderr.isEmpty ? result.stdout : result.stderr)
        }
        return result.stderr.isEmpty ? result.stdout : result.stderr
    }

    /// H3 landing 1b (the origin pin): the fetch of a project whose repository is not exempt. It names the pinned address,
    /// never a remote name, and brings the pin's branches into `refs/remotes/<pin name>/*` (the argv is
    /// `HostGitOriginPinArguments.fetchAll`). The failure text names the pin's name, never the address.
    @discardableResult
    public func fetch(pin: HostGitOriginPin, prune: Bool = true, in root: String) async throws -> String {
        let args = HostGitOriginPinArguments.fetchAll(pin, prune: prune)
        let result = try await git.run(args, in: root, timeout: GitRunner.defaultTimeout)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git fetch" + (prune ? " --prune " : " ") + pin.name,
                status: result.status,
                stderr: result.stderr.isEmpty ? result.stdout : result.stderr)
        }
        return result.stderr.isEmpty ? result.stdout : result.stderr
    }

    // MARK: - Internals

    /// Refuse an argv-unsafe value before it reaches `git`. The UI validates as you type; this is
    /// the backstop for any other caller.
    private func validate(name: String, url: String? = nil) throws {
        if let reason = Self.validateName(name) {
            throw GitError.spawnFailed("Invalid remote name “\(name)”: \(reason)")
        }
        if let url, let reason = Self.validateURL(url) {
            throw GitError.spawnFailed("Invalid remote URL: \(reason)")
        }
    }
}

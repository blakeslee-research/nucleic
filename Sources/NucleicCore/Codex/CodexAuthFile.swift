import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaPluginCodex
import HydrangeaRuntime

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Keeps a containerized Codex login coherent with the host's `~/.codex/auth.json` — the single
/// credential lineage every non-sandbox `codex` client already shares (LOGIN SYNC, the Codex
/// counterpart to ``ClaudeLoginKeychain``).
///
/// **Why this exists.** Codex's ChatGPT-subscription login is a plain JSON file, `~/.codex/auth.json`,
/// holding a short-lived `access_token`, a long-lived `refresh_token`, and a `last_refresh`
/// timestamp. When the access token expires the client refreshes it *and rotates the refresh token*
/// — OpenAI issues one refresh token per (account, OAuth client) and revokes the previous one, so a
/// stale refresh token used afterward fails with "your refresh token was revoked." Every normal
/// consumer read-modify-writes that ONE file in place, so rotation stays coherent.
///
/// The sandbox runs against a per-session *copy* of `~/.codex` (``SessionController/seedAgentHome``),
/// which turned the container into an ISOLATED second copy of the same refresh-token family: the
/// containerized `codex` refreshes and rotates the token, the new one stays trapped in the container
/// file, and the host keeps the now-revoked one (and vice-versa). At the next refresh on the other
/// side, OpenAI rejects the stale token — which is exactly why Codex worked on the host but died in
/// Nucleic Control containers.
///
/// This type closes the loop, hub-and-spoke through the host file: at turn start the freshest of
/// {host, container} is pushed into the container, and after a turn the container's (possibly
/// refreshed) credential is written BACK to the host when it is strictly newer
/// (``copyIfNewer(from:to:)``). Newest-wins is decided by `last_refresh`
/// (``shouldReplace(candidate:current:)``); all file mutation is serialized on one lock so concurrent
/// sessions can't clobber each other, and a nil/unparseable current is treated conservatively so a
/// good login is never downgraded.
///
/// macOS-only host-side glue (like the rest of `NucleicCore`); the container runs a prebuilt `codex`,
/// never this code.
public enum CodexAuthFile {
    /// Serializes the read-compare-write across sessions in this one process.
    private static let lock = NSLock()

    /// Kill switch for the real file touch, shared with ``ClaudeLoginKeychain`` so the same test
    /// bootstrap disables both login-sync paths. `nonisolated(unsafe)`: written once before any
    /// session runs, then only read.
    public nonisolated(unsafe) static var disabled: Bool =
        ProcessInfo.processInfo.environment["NUCLEIC_DISABLE_LOGIN_SYNC"] == "1"

    // MARK: - Reconciliation (copy newest)

    /// Copy `from` over `to` when `from` is a valid login **strictly newer** than what's at `to`
    /// (or `to` is missing/unreadable) — used both to seed the freshest credential into the container
    /// at turn start (host → container) and to write a refreshed one back afterward (container →
    /// host). Best-effort and host-side; a no-op when the source is missing/invalid or the
    /// destination is already at least as new. Preserves `0600` on the written file.
    ///
    /// Both paths are read and written as the user's own files, links included. A path under a
    /// session home is a name the container can make anything of, so it never goes through here:
    /// the session-home side uses ``pushToSessionHome(from:to:)`` and
    /// ``adoptFromSessionHome(at:into:)``.
    public static func copyIfNewer(from: String, to: String) {
        guard !disabled else { return }
        guard let source = try? String(contentsOfFile: from, encoding: .utf8),
            isValidLogin(source)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        let current = try? String(contentsOfFile: to, encoding: .utf8)
        guard shouldReplace(candidate: source, current: current) else { return }
        guard (try? source.write(toFile: to, atomically: true, encoding: .utf8)) != nil else { return }
        try? SecretFile.restrictToOwner(path: to, isDirectory: false)
    }

    /// Host → session home, at turn start: the user's login at `hostPath` (the user's own file,
    /// read as before) lands at `homePath` when it is a valid login strictly newer than what is
    /// there. The home side is the container's to rewrite, so: what is there is read without
    /// following a link, without blocking and within 1 MiB (a link, FIFO, directory or oversized
    /// file reads as "nothing there", so a fresh copy replaces it), and the write replaces the
    /// directory entry (`SecretFile.write`: a temporary file in the same directory renamed over the
    /// name, mode 0600 set on the descriptor, no `chmod` by path afterwards). A directory at the
    /// name cannot be replaced; the push then writes nothing.
    public static func pushToSessionHome(from hostPath: String, to homePath: String) {
        guard !disabled else { return }
        guard let source = try? String(contentsOfFile: hostPath, encoding: .utf8),
            isValidLogin(source)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        let current = AgentHomeLogin.readLogin(atPath: homePath)
        guard shouldReplace(candidate: source, current: current) else { return }
        _ = AgentHomeLogin.replaceFile(atPath: homePath, with: Data(source.utf8))
    }

    /// Session home → host, after a turn: the login the container left at `homePath` replaces the
    /// user's at `hostPath` when it is a valid login strictly newer (the adoption rule is the
    /// same as ``copyIfNewer(from:to:)``'s). The read of the home side is the no-follow,
    /// non-blocking, bounded one (see ``pushToSessionHome(from:to:)``): a link, FIFO, directory or
    /// oversized file adopts nothing. The host side is the user's own file and is written as before.
    public static func adoptFromSessionHome(at homePath: String, into hostPath: String) {
        guard !disabled else { return }
        guard let source = AgentHomeLogin.readLogin(atPath: homePath), isValidLogin(source)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        let current = try? String(contentsOfFile: hostPath, encoding: .utf8)
        guard shouldReplace(candidate: source, current: current) else { return }
        guard (try? source.write(toFile: hostPath, atomically: true, encoding: .utf8)) != nil
        else { return }
        try? SecretFile.restrictToOwner(path: hostPath, isDirectory: false)
    }

    /// Whether `candidate` should replace `current`. The I/O-free core of the newest-wins rule
    /// (unit-tested without touching a real file), delegating to NucleicProtocol's
    /// `CodexCredentialFormat` so the phone vault reconciles with the exact same rule:
    /// `candidate` must be a valid, timestamped login; a nil `current` (destination missing)
    /// means seed it; an unparseable `current` is treated as stale (a valid candidate wins);
    /// otherwise the strictly-later `last_refresh` wins. Identical bytes are a no-op.
    public static func shouldReplace(candidate: String, current: String?) -> Bool {
        CodexCredentialFormat.shouldReplace(candidate: candidate, current: current)
    }

    // MARK: - Pure parsing (shared with the phone via NucleicProtocol's CodexCredentialFormat)

    /// The `last_refresh` timestamp (seconds since epoch) from an `auth.json` string, or nil if
    /// absent/unparseable. Codex writes it as an ISO-8601 UTC string, with or without fractional
    /// seconds (e.g. `"2026-07-09T10:56:59.068487Z"`); both forms parse.
    public static func lastRefresh(_ json: String) -> Double? {
        CodexCredentialFormat.lastRefresh(json)
    }

    /// Whether `json` is a usable Codex ChatGPT login: a `tokens` object carrying a non-empty
    /// `refresh_token`. Guards the sync from ever propagating a truncated/half-written file, or an
    /// API-key-only `auth.json` (no refresh lineage to reconcile).
    public static func isValidLogin(_ json: String) -> Bool {
        CodexCredentialFormat.isValidLogin(json)
    }

    // MARK: - ChatGPT subscription plan

    /// The ChatGPT subscription plan carried by a Codex `auth.json`, normalized to lowercase
    /// (`"plus"`, `"pro"`, …), or `nil` when the login does not advertise one.
    ///
    /// Codex obtains this from the JWT's `chatgpt_plan_type` claim. Depending on the auth-server
    /// generation, that claim has appeared either at the payload root or inside OpenAI's
    /// `https://api.openai.com/auth` namespace, and in either the access or ID token. Check all
    /// supported shapes so a harmless token-layout change does not hide an entitled feature.
    ///
    /// The JWT is deliberately decoded without signature verification, just as Codex does when
    /// deriving local account metadata. This value controls presentation only; the Codex service
    /// remains authoritative when a turn is submitted. The parse is the Codex plugin's
    /// (`CodexCredentialFile`, A2 P10).
    public static func subscriptionPlanType(_ json: String) -> String? {
        CodexCredentialFile().subscriptionPlanType(json)
    }

    /// Read the current host Codex login's ChatGPT plan. A missing, API-key-only, or malformed
    /// credential returns `nil` rather than guessing an entitlement.
    public static func currentSubscriptionPlanType(
        authFileURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
    ) -> String? {
        guard !disabled else { return nil }
        guard let json = try? String(contentsOf: authFileURL, encoding: .utf8) else { return nil }
        return subscriptionPlanType(json)
    }
}

/// The host's handling of the login file under a session home's agent directory (`.codex`,
/// `.grok`), where the container (assume it hostile) can replace any name at any time with a
/// symbolic link, a FIFO or a directory, because the session home is mounted read-write into it.
///
/// A stopgap by `lstat` checks, by path. The descriptor-relative rewrite (the directory held
/// open, every step an `openat` with `O_NOFOLLOW` from it) is left for a later slice. What the
/// stopgap does and does not close:
///
/// - CLOSED, with no race needed by the attacker: a link (or FIFO, or directory) ALREADY sitting
///   at the agent directory's name (`.codex`, `.grok`), at the login file's name, at the lock
///   file's name (`auth.json.lock`) or at a temporary name when the step runs. Each is refused,
///   unlinked as an entry, or replaced as an entry, and nothing is read or written through it.
/// - NOT CLOSED: a SWAP of the agent directory (or, in the shared container, of the session
///   home itself) between the check and the effect. Every step resolves the directory by path
///   again after its `lstat`, so a container that flips `.codex` or `.grok` between a real
///   directory and a link in a loop can make the host remove a login file in, or install one
///   into, the link's target. That target can be the user's own `~/.codex` or `~/.grok`: in
///   API-key mode the user's own login file is removed; in sign-in mode one login can be
///   written over the other (the Codex login into `~/.grok`, or the reverse). A container can
///   attempt the swap once per turn. Left for the slice that makes these steps relative to an
///   open directory descriptor.
///
/// The rules:
///
/// - The agent directory is used only when `lstat` says it is a real directory. Directly before
///   the seeding (``prepareDirectory(_:inHome:sessionTag:log:)``) a link or any other kind is
///   unlinked (`unlink` never follows, and fails on a directory) so the seeding makes a fresh
///   directory; directly before each login step (``loginDirectoryUsable(_:inHome:sessionTag:log:)``)
///   such an entry skips the step for the turn instead.
/// - The login file is removed by `unlink` of the entry itself, and only when it is a regular
///   file or a link; anything else is left and logged.
/// - A login file on the session-home side is read without following a link, without blocking
///   and within ``readLimit``, through `ClaudeSessionHomeScrub.readRegularFile`; it is written
///   by `SecretFile.write`, which replaces the directory entry.
/// - Nothing logged carries a path or a value: the session's short id and the agent directory's
///   name from the closed ``AgentDirectory`` set.
enum AgentHomeLogin {
    /// The agent directories under a session home that hold a login file.
    enum AgentDirectory: String, Sendable, CaseIterable {
        case codex = ".codex"
        case grok = ".grok"
    }

    /// The largest login file read from a session home. A login file is a few kilobytes.
    static let readLimit = 1 << 20

    static let loginFileName = "auth.json"

    private static func join(_ directory: String, _ name: String) -> String {
        (directory as NSString).appendingPathComponent(name)
    }

    /// The agent directory's path under `home`.
    static func directoryPath(_ directory: AgentDirectory, inHome home: String) -> String {
        join(home, directory.rawValue)
    }

    /// The login file's path under `home`.
    static func loginFilePath(_ directory: AgentDirectory, inHome home: String) -> String {
        join(directoryPath(directory, inHome: home), loginFileName)
    }

    /// Whether `path` is a directory, by `lstat`: a link to a directory is not.
    static func isRealDirectory(atPath path: String) -> Bool {
        var status = stat()
        return lstat(path, &status) == 0 && status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
    }

    // MARK: - Reads and writes on the session-home side

    /// The login at `path` on the session-home side, or nil: opened without following a link and
    /// without blocking, required to be a regular file, read within ``readLimit``.
    static func readLogin(atPath path: String) -> String? {
        guard let data = ClaudeSessionHomeScrub.readRegularFile(atPath: path, limit: readLimit)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Writes `data` as a regular, owner-only file at `path`, replacing whatever directory entry is
    /// there (a link included: it is replaced, never followed). True when the file is in place.
    static func replaceFile(atPath path: String, with data: Data) -> Bool {
        do {
            try SecretFile.write(data, to: URL(fileURLWithPath: path))
            return true
        } catch SecretFileError.committedButNotDurable {
            return true
        } catch {
            return false
        }
    }

    // MARK: - The agent directory

    /// Directly before the seeding of `directory` under `home`: a link or any other kind of entry
    /// at the name is unlinked (its target untouched; a real directory, empty or not, is never
    /// removed) so the seeding finds the name absent and makes a fresh directory. One line, from a
    /// closed vocabulary, is logged. True when the name is afterwards absent or a real directory.
    @discardableResult
    static func prepareDirectory(
        _ directory: AgentDirectory, inHome home: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) -> Bool {
        let path = directoryPath(directory, inHome: home)
        switch ClaudeSessionHomeScrub.entryKind(atPath: path) {
        case .absent:
            return true
        case .other where isRealDirectory(atPath: path):
            return true
        case .regularFile, .symlink, .other:
            break
        }
        guard unlink(path) == 0 else {
            log.notice(
                "Agent home \(sessionTag): could not replace a link or special entry at \(directory.rawValue)")
            return false
        }
        log.notice(
            "Agent home \(sessionTag): replaced a link or special entry at \(directory.rawValue)")
        return true
    }

    /// Directly before a login step: true when the agent directory is absent or a real directory.
    /// Anything else (a link, a file, a FIFO) writes one line and answers false: the step is skipped
    /// for this turn, which then runs with whatever login file the home has.
    static func loginDirectoryUsable(
        _ directory: AgentDirectory, inHome home: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) -> Bool {
        let path = directoryPath(directory, inHome: home)
        switch ClaudeSessionHomeScrub.entryKind(atPath: path) {
        case .absent:
            return true
        case .other where isRealDirectory(atPath: path):
            return true
        case .regularFile, .symlink, .other:
            log.notice(
                "Agent home \(sessionTag): \(directory.rawValue) is not a directory; login step skipped")
            return false
        }
    }

    // MARK: - The four login steps (each checks the directory directly before its own effect)

    /// API-key mode: removes the login file of `directory` under `home` by `unlink` of the entry
    /// itself, only when it is a regular file or a link. A directory or other kind is left, logged.
    static func removeLogin(
        _ directory: AgentDirectory, inHome home: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) {
        guard loginDirectoryUsable(directory, inHome: home, sessionTag: sessionTag, log: log)
        else { return }
        let path = loginFilePath(directory, inHome: home)
        switch ClaudeSessionHomeScrub.entryKind(atPath: path) {
        case .absent:
            return
        case .regularFile, .symlink:
            _ = unlink(path)
        case .other:
            log.notice(
                "Agent home \(sessionTag): \(loginFileName) under \(directory.rawValue) is not a file or a link; left in place")
        }
    }

    /// OAuth mode, Codex: pushes the user's login at `hostPath` into the home.
    static func pushCodexLogin(
        from hostPath: String, inHome home: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) {
        guard loginDirectoryUsable(.codex, inHome: home, sessionTag: sessionTag, log: log)
        else { return }
        CodexAuthFile.pushToSessionHome(
            from: hostPath, to: loginFilePath(.codex, inHome: home))
    }

    /// OAuth mode, Grok: pushes the user's login at `hostPath` into the home.
    static func pushGrokLogin(
        from hostPath: String, inHome home: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) {
        guard loginDirectoryUsable(.grok, inHome: home, sessionTag: sessionTag, log: log)
        else { return }
        GrokAuthFile.pushToSessionHome(
            from: hostPath, to: loginFilePath(.grok, inHome: home))
    }

    /// After a turn: whether the login file of `directory` under `home` can be read back at all,
    /// that is the agent directory is a real directory and the file is a regular file, else one line
    /// (when something other than nothing is there) and false: nothing is adopted.
    static func loginReadable(
        _ directory: AgentDirectory, inHome home: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) -> Bool {
        let agentDirectory = directoryPath(directory, inHome: home)
        guard isRealDirectory(atPath: agentDirectory) else {
            if ClaudeSessionHomeScrub.entryKind(atPath: agentDirectory) != .absent {
                log.notice(
                    "Agent home \(sessionTag): \(directory.rawValue) is not a directory; nothing adopted")
            }
            return false
        }
        switch ClaudeSessionHomeScrub.entryKind(atPath: loginFilePath(directory, inHome: home)) {
        case .regularFile:
            return true
        case .absent:
            return false
        case .symlink, .other:
            log.notice(
                "Agent home \(sessionTag): \(loginFileName) under \(directory.rawValue) is not a regular file; nothing adopted")
            return false
        }
    }

    /// After a Codex turn: adopts the container's login into `hostPath` when it looks newer.
    static func adoptCodexLogin(
        fromHome home: String, into hostPath: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) {
        guard loginReadable(.codex, inHome: home, sessionTag: sessionTag, log: log) else { return }
        CodexAuthFile.adoptFromSessionHome(
            at: loginFilePath(.codex, inHome: home), into: hostPath)
    }

    /// After a Grok turn: adopts the container's login into `hostPath` when it looks newer.
    static func adoptGrokLogin(
        fromHome home: String, into hostPath: String, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) {
        guard loginReadable(.grok, inHome: home, sessionTag: sessionTag, log: log) else { return }
        GrokAuthFile.adoptFromSessionHome(
            at: loginFilePath(.grok, inHome: home), into: hostPath)
    }
}

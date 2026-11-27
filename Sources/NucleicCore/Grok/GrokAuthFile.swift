import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaPluginGrok

#if canImport(Darwin)
import Darwin
#else
#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
#endif

/// Keeps a containerized Grok login coherent with the host's `~/.grok/auth.json` — the Grok
/// counterpart to ``CodexAuthFile`` (LOGIN SYNC) and the persistence half of ``GrokCredentialBroker``.
///
/// **Why this exists.** Grok's subscription login is a JSON map of *scope id*
/// (`"{issuer}::{client_id}"`) → credential entry, holding a short-lived `key`/`access_token`, a
/// long-lived `refresh_token`, and an `expires_at`. When the access token expires the CLI refreshes
/// it in place and pushes `expires_at` forward. Nucleic runs each session against a per-session copy
/// of `~/.grok` (``SessionController/seedAgentHome``), so without reconciliation a container's
/// refreshed token would stay trapped in the container while the host kept an expiring one — the
/// same divergence ``CodexAuthFile`` exists to close.
///
/// Two rules make writing this file safe even though a live `grok` may be reading it:
///
/// - **Merge, never replace.** A user can hold an enterprise-OIDC or API-key scope alongside their
///   x.ai login. ``write(_:to:)`` overlays only the scopes the candidate carries and preserves every
///   other entry (and every unknown field the CLI may add later).
/// - **Take the CLI's own lock.** The CLI coordinates its read-modify-writes with an `flock` on
///   `auth.json.lock`; so does this, so a concurrent refresh can't be clobbered mid-rotation.
///
/// The CLI hot-reloads the file — `docs/user-guide/02-authentication.md` §Hot Reload explicitly
/// sanctions an external writer — so a login lands without restarting anything.
public enum GrokAuthFile {
    /// Kill switch for the real file touch, shared with ``ClaudeLoginKeychain`` and
    /// ``CodexAuthFile`` so the same test bootstrap disables every login-sync path.
    /// `nonisolated(unsafe)`: written once before any session runs, then only read.
    public nonisolated(unsafe) static var disabled: Bool =
        ProcessInfo.processInfo.environment["NUCLEIC_DISABLE_LOGIN_SYNC"] == "1"

    /// The host's credential file — `~/.grok/auth.json`, relocatable via `GROK_HOME` exactly as the
    /// CLI relocates it.
    public static var hostAuthFileURL: URL {
        GrokUsageFetcher.grokHome.appendingPathComponent("auth.json")
    }

    // MARK: - Reconciliation (copy newest)

    /// Copy `from` over `to` when `from` is a valid login **strictly newer** than what's at `to`
    /// (or `to` is missing/unreadable) — used both to seed the freshest credential into the
    /// container at turn start (host → container) and to write a refreshed one back afterwards
    /// (container → host). Best-effort; a no-op when the source is missing/invalid or the
    /// destination is already at least as new. Preserves foreign scopes at `to` and `0600` on the
    /// written file.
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
        write(source, to: URL(fileURLWithPath: to))
    }

    /// Host → session home, at turn start: the user's login at `hostPath` (the user's own file,
    /// read as before) lands at `homePath`, merged into what is there, unless what is there is
    /// newer. This is ``write(_:to:force:)`` for a name the container can rewrite; see
    /// ``writeToSessionHome(_:to:)``.
    public static func pushToSessionHome(from hostPath: String, to homePath: String) {
        guard !disabled else { return }
        guard let source = try? String(contentsOfFile: hostPath, encoding: .utf8),
            isValidLogin(source)
        else { return }
        writeToSessionHome(source, to: URL(fileURLWithPath: homePath))
    }

    /// Session home → host, after a turn: the login the container left at `homePath` goes to
    /// `hostPath` through ``write(_:to:force:)`` (merged into the user's file, newest-wins, under
    /// the user's own `auth.json.lock`) when it is a valid login. The read of the home side is the
    /// no-follow, non-blocking, bounded one (``AgentHomeLogin/readLogin(atPath:)``): a link,
    /// FIFO, directory or oversized file adopts nothing. The adoption rule itself is unchanged.
    public static func adoptFromSessionHome(at homePath: String, into hostPath: String) {
        guard !disabled else { return }
        guard let source = AgentHomeLogin.readLogin(atPath: homePath), isValidLogin(source)
        else { return }
        write(source, to: URL(fileURLWithPath: hostPath))
    }

    /// ``write(_:to:force:)`` for a login file under a session home, where the container can
    /// replace any name with a link, a FIFO or a directory:
    ///
    /// - The agent directory is not created by a call that follows a link or `chmod`s by path: it
    ///   must be a real directory (`lstat`), or absent and then made with `mkdir`, mode 0700.
    /// - The lock file is opened without following a link and must be a regular file
    ///   (``AdvisoryFileLock/init(sessionHomePath:)``); the wait stays bounded at 5 seconds, so a
    ///   container that holds the lock costs one turn setup at most 5 seconds, and a link, FIFO or
    ///   directory at its name costs nothing (the write goes on without a lock, as it does for a
    ///   lock that cannot be taken).
    /// - What is there now is read without following a link, without blocking and within 1 MiB,
    ///   so a link to a file of the user's reads as nothing and none of its keys can be merged in.
    ///   The merge therefore carries only the container's own regular file (its other scopes, and
    ///   a newer login of its own, which the newest-wins rule then keeps by not writing at all).
    /// - The write replaces the directory entry (`SecretFile.write`) and sets the mode on the
    ///   descriptor; no `chmod` by path follows.
    ///
    /// What this closes is a link (or FIFO or directory) already at `.grok`, at `auth.json`, at
    /// `auth.json.lock` or at the temporary name. What it does NOT close is a swap of `.grok` (or,
    /// in the shared container, of the session home) between the `lstat` and a later step, since
    /// every step resolves the directory by path again: the host can then merge or install the
    /// login in the swap's target, which can be the user's own `~/.codex` (the other login's
    /// file). A container can attempt that once per turn. It is left for the slice that makes
    /// these steps relative to an open directory descriptor (see ``AgentHomeLogin``).
    @discardableResult
    static func writeToSessionHome(_ json: String, to url: URL) -> Bool {
        guard !disabled else { return false }
        let dir = url.deletingLastPathComponent()
        guard ensureSessionHomeDirectory(atPath: dir.path) else { return false }

        let lock = AdvisoryFileLock(
            sessionHomePath: dir.appendingPathComponent("auth.json.lock").path)
        lock?.acquire(timeout: 5)
        defer { lock?.release() }

        let current = AgentHomeLogin.readLogin(atPath: url.path)
        guard shouldReplace(candidate: json, current: current) else { return false }
        guard let merged = GrokCredentialFormat.merge(candidate: json, into: current) else {
            return false
        }
        return AgentHomeLogin.replaceFile(atPath: url.path, with: Data(merged.utf8))
    }

    /// The agent directory under a session home is, afterwards, a real directory: true when it
    /// already was (`lstat`) or was just made by `mkdir`, which does not follow a link at the final
    /// name (a swap of the directory after this check is not covered, see ``AgentHomeLogin``).
    /// Only the last component is made (the session home above it is the verified one).
    private static func ensureSessionHomeDirectory(atPath path: String) -> Bool {
        if AgentHomeLogin.isRealDirectory(atPath: path) { return true }
        guard ClaudeSessionHomeScrub.entryKind(atPath: path) == .absent,
            mkdir(path, 0o700) == 0
        else { return false }
        return AgentHomeLogin.isRealDirectory(atPath: path)
    }

    /// Merge `json`'s scopes into the file at `url` under the CLI's `auth.json.lock`, but only when
    /// the newest-wins rule says the candidate should land. Returns whether the file now carries the
    /// candidate. Used by both the broker (a deliberate sign-in) and the credential mesh.
    ///
    /// - Parameter force: bypass newest-wins. An explicit user sign-in is authoritative — it may be
    ///   switching accounts, and a "newer" token for the *old* account must not win — so the broker
    ///   passes true; background syncs never do.
    @discardableResult
    public static func write(_ json: String, to url: URL, force: Bool = false) -> Bool {
        guard !disabled else { return false }
        let dir = url.deletingLastPathComponent()
        guard (try? SecretFile.createDirectory(at: dir)) != nil else { return false }

        let lock = AdvisoryFileLock(path: dir.appendingPathComponent("auth.json.lock").path)
        lock?.acquire(timeout: 5)
        defer { lock?.release() }

        let current = try? String(contentsOf: url, encoding: .utf8)
        guard force || shouldReplace(candidate: json, current: current) else { return false }
        guard let merged = GrokCredentialFormat.merge(candidate: json, into: current) else {
            return false
        }
        guard (try? SecretFile.write(Data(merged.utf8), to: url)) != nil else { return false }
        try? SecretFile.restrictToOwner(path: url.path, isDirectory: false)
        return true
    }

    /// Remove the host's Grok login — the local half of a mesh-wide "sign out everywhere". Takes
    /// the same lock as a write so it can't race a refresh, and removes the whole file rather than
    /// one scope: a revocation the user asked for should not leave a stale sibling entry behind.
    public static func clear(at url: URL = GrokAuthFile.hostAuthFileURL) {
        guard !disabled else { return }
        let lock = AdvisoryFileLock(path: url.deletingLastPathComponent()
            .appendingPathComponent("auth.json.lock").path)
        lock?.acquire(timeout: 5)
        defer { lock?.release() }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Pure parsing (shared with the phone via NucleicProtocol's GrokCredentialFormat)

    /// Whether `candidate` should replace `current`, by strictly-later `expires_at`. The I/O-free
    /// core of the newest-wins rule, delegating to NucleicProtocol so the phone vault reconciles
    /// with the exact same rule.
    public static func shouldReplace(candidate: String, current: String?) -> Bool {
        GrokCredentialFormat.shouldReplace(candidate: candidate, current: current)
    }

    /// The reconciled entry's `expires_at` (seconds since epoch), or nil — the mesh freshness stamp.
    public static func expiresAt(_ json: String) -> Double? {
        GrokCredentialFormat.expiresAt(json)
    }

    /// Whether `json` is a login the CLI would actually select. Guards the sync from propagating a
    /// truncated file, or one whose only entry is the legacy web-login scope the CLI ignores.
    public static func isValidLogin(_ json: String) -> Bool {
        GrokCredentialFormat.isValidLogin(json)
    }

    /// The signed-in account's label (its email, where the token carried one) for the
    /// "who is signed in" affordances, or nil. The read is the Grok plugin's (A2 P10).
    public static func accountLabel(_ json: String) -> String? {
        GrokCredentialFile().accountLabel(json)
    }

    /// The host's `auth.json` contents when they amount to a login the CLI would actually select,
    /// else nil — the read the credential mesh offers as the `grok-auth` payload. Validity is part
    /// of the read on purpose: a file carrying only the legacy web-login scope reads as signed out
    /// to the CLI, so provisioning it to a runner would sign that runner *out*.
    public static func hostLoginJSON(at url: URL = GrokAuthFile.hostAuthFileURL) -> String? {
        guard let json = try? String(contentsOf: url, encoding: .utf8), isValidLogin(json)
        else { return nil }
        return json
    }

    /// Whether the host currently holds a usable Grok subscription login.
    public static func hasHostLogin(at url: URL = GrokAuthFile.hostAuthFileURL) -> Bool {
        hostLoginJSON(at: url) != nil
    }
}

/// A minimal advisory `flock` wrapper — the same lock file and mechanism the Grok CLI uses to
/// serialize its own `auth.json` read-modify-writes, so Nucleic and a running `grok` interleave
/// rather than clobber. Best-effort by design: a lock we cannot take is not a reason to lose a
/// user's sign-in, so callers proceed after the timeout.
///
/// (Named "advisory" to keep it distinct from ``FileLock`` in `Conflict.swift`, which is an
/// unrelated UI value type: one repo file plus the sessions holding and queued behind it.)
final class AdvisoryFileLock {
    private let descriptor: Int32
    private var held = false

    init?(path: String) {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        descriptor = fd
    }

    /// Poll for the lock up to `timeout` seconds. Returns whether it was taken.
    @discardableResult
    func acquire(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                held = true
                return true
            }
            usleep(50_000)
        } while Date() < deadline
        return false
    }

    /// The lock file under a session home, where the container can make any name a link, a FIFO or
    /// a directory: opened without following a link and without blocking, and required to be a
    /// regular file, else nil (the caller then goes on without a lock, as for a lock it cannot
    /// take). A link is never opened, so `O_CREAT` creates nothing through one.
    init?(sessionHomePath path: String) {
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            close(fd)
            return nil
        }
        descriptor = fd
    }

    func release() {
        if held { flock(descriptor, LOCK_UN) }
        held = false
        close(descriptor)
    }
}

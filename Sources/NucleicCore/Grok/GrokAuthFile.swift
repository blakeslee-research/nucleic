import Foundation
import HydrangeaProtocol
import HydrangeaCore

#if canImport(Darwin)
import Darwin
#else
import Glibc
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
    public static func copyIfNewer(from: String, to: String) {
        guard !disabled else { return }
        guard let source = try? String(contentsOfFile: from, encoding: .utf8),
            isValidLogin(source)
        else { return }
        write(source, to: URL(fileURLWithPath: to))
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
    /// "who is signed in" affordances, or nil.
    public static func accountLabel(_ json: String) -> String? {
        guard let entry = GrokCredentialFormat.reconciledEntry(json) else { return nil }
        for field in ["email", "principal_display_name"] {
            if let value = entry[field] as? String, !value.isEmpty { return value }
        }
        return nil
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

    func release() {
        if held { flock(descriptor, LOCK_UN) }
        held = false
        close(descriptor)
    }
}

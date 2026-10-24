import Foundation
import HydrangeaProtocol
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// What a stored login is doing, kept beside its credential file (`credential.<kind>.status`) so a
/// separate process (`hydrangead --check`, `hydrangead login`) reads what the running daemon last
/// learned without asking it. Times are seconds since the epoch.
public struct HydrangeadCredentialStatus: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, Equatable {
        /// The credential is usable (it may be due a refresh).
        case signedIn
        /// The provider rejected the refresh token: only a new sign-in restores the login.
        case needsLogin
    }

    public var version: Int = 1
    public var state: State
    /// The last sign-in, adoption of a fresher file or successful refresh.
    public var refreshedAt: Double?
    /// The last refresh attempt, successful or not.
    public var attemptedAt: Double?
    /// Why the state is what it is, in words an operator can act on. Never holds a token.
    public var detail: String?

    public init(
        state: State, refreshedAt: Double? = nil, attemptedAt: Double? = nil, detail: String? = nil
    ) {
        self.state = state
        self.refreshedAt = refreshedAt
        self.attemptedAt = attemptedAt
        self.detail = detail
    }
}

public struct HydrangeadCredentialStoreError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The daemon's credential files: the node's rooted secrets directory
/// (`HydrangeadConfiguration.secretsDirectory`, a 0700 directory of 0600 files). One file per
/// kind, named `credential.<kind>`:
///
/// - a static provider key holds the key as UTF-8 text;
/// - an OAuth kind holds the provider's own credential file, byte for byte what its plugin's codec
///   reads and writes (`AgentCredentialFileCodec`), so a login the daemon holds is a login the
///   provider's CLI would use.
///
/// Beside an OAuth credential live `credential.<kind>.status` (see ``HydrangeadCredentialStatus``)
/// and, for a provider whose CLI reads its login from a home directory, the home the daemon keeps
/// that file in for the CLI (`home/<kind>/<file>`).
///
/// Every write is a temporary file in the same directory created 0600, synced and renamed over the
/// target, so a reader sees the old file or the new one and a crash leaves no half-written login.
public struct HydrangeadCredentialStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    static func stem(_ kind: CredentialKind) -> String {
        kind.rawValue.replacingOccurrences(of: "/", with: "_")
    }

    /// The file a kind's credential lives in.
    public func credentialURL(_ kind: CredentialKind) -> URL {
        directory.appendingPathComponent("credential.\(Self.stem(kind))")
    }

    public func statusURL(_ kind: CredentialKind) -> URL {
        directory.appendingPathComponent("credential.\(Self.stem(kind)).status")
    }

    /// The directory a provider CLI is pointed at to find its login.
    public func homeDirectory(_ kind: CredentialKind) -> URL {
        directory.appendingPathComponent("home", isDirectory: true)
            .appendingPathComponent(Self.stem(kind), isDirectory: true)
    }

    /// The directory holding each session container's home of `kind`, one subdirectory per session.
    /// A sibling of `home/`, never inside it, so the daemon's own CLI home stays free of them.
    public func sessionHomesDirectory(_ kind: CredentialKind) -> URL {
        directory.appendingPathComponent("session-homes", isDirectory: true)
            .appendingPathComponent(Self.stem(kind), isDirectory: true)
    }

    /// The credential's text, or nil when there is none (absent, unreadable or blank).
    public func read(_ kind: CredentialKind) -> String? {
        Self.text(at: credentialURL(kind))
    }

    /// When the credential file was last written.
    public func modificationDate(_ kind: CredentialKind) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: credentialURL(kind).path))?[
            .modificationDate] as? Date
    }

    public func write(_ text: String, kind: CredentialKind) throws {
        try Self.writeSecret(Data(text.utf8), to: credentialURL(kind))
    }

    public func status(_ kind: CredentialKind) -> HydrangeadCredentialStatus? {
        guard let data = try? Data(contentsOf: statusURL(kind)) else { return nil }
        return try? JSONDecoder().decode(HydrangeadCredentialStatus.self, from: data)
    }

    public func setStatus(_ status: HydrangeadCredentialStatus, kind: CredentialKind) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try Self.writeSecret(try encoder.encode(status), to: statusURL(kind))
    }

    /// Create the directory (0700) and prove this process can write in it, so a sign-in that cannot
    /// be stored fails before the person has signed in rather than after.
    public func prepare() throws {
        let probe = directory.appendingPathComponent(".probe")
        try Self.writeSecret(Data(), to: probe)
        unlink(probe.path)
    }

    /// Remove the credential and everything kept beside it, the session homes included.
    public func remove(_ kind: CredentialKind) {
        let fm = FileManager.default
        try? fm.removeItem(at: credentialURL(kind))
        try? fm.removeItem(at: statusURL(kind))
        try? fm.removeItem(at: homeDirectory(kind))
        try? fm.removeItem(at: sessionHomesDirectory(kind))
    }

    static func text(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8)
        else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// Write `data` to `url` as a 0600 file, creating its directories 0700.
    static func writeSecret(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parent, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw HydrangeadCredentialStoreError("cannot create \(parent.path): \(error)")
        }
        let temporary = parent.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else {
            throw HydrangeadCredentialStoreError(
                "cannot write \(parent.path): \(String(cString: strerror(errno)))")
        }
        var failure: String?
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = posixWrite(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = String(cString: strerror(errno))
                    return
                }
                offset += written
            }
        }
        if failure == nil, fsync(descriptor) != 0 { failure = String(cString: strerror(errno)) }
        close(descriptor)
        if failure == nil, rename(temporary.path, url.path) != 0 {
            failure = String(cString: strerror(errno))
        }
        if let failure {
            unlink(temporary.path)
            throw HydrangeadCredentialStoreError("cannot write \(url.path): \(failure)")
        }
    }
}

/// `write(2)` under a name the store's `write(_:kind:)` does not shadow.
private func posixWrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    write(descriptor, bytes, count)
}

extension HydrangeadCredentialStore {
    /// The daemon's credential-sealing key (a raw 32-byte X25519 private key, 0600): what devices
    /// seal a provision to (``HydrangeadCredentialDelegate``). Not a credential: ``remove(_:)``
    /// leaves it.
    public var sealingKeyURL: URL {
        directory.appendingPathComponent("credential-sealing.key")
    }
}

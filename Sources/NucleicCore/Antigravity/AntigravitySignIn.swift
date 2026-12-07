import Foundation

// Google Antigravity sign-in: the host's half, as plain values and file operations.
//
// Antigravity's terms (antigravity.google/terms §6) forbid using its OAuth tokens outside the
// Antigravity runtime, so Nucleic never reads, copies, refreshes or proxies one. `agy` itself runs
// the Google sign-in (its ACP `oauth-personal` method, a loopback `redirect_uri` it listens on),
// exchanges the code with a PKCE secret only it holds, and writes its token into a per-Mac store
// that Nucleic mounts into Antigravity containers. Nucleic only:
//   - opens the Google URL `agy` asks to open (an `xdg-open` stand-in records it in the store),
//   - relays the browser's callback bytes from the Mac's loopback port to `agy`'s listener,
//   - points each session's token entry at the store with a symlink (verified on agy 1.5.25:
//     `agy` reads the token through a link and leaves the link in place).
// Whether the token file exists is checked; its contents never are.

/// The per-Mac Antigravity sign-in store: `agy`'s `$HOME` during sign-in, and the token every
/// Antigravity session links to. Owner-only, never synced to the mesh (a mesh peer signs in itself).
public struct AntigravitySignInStore: Sendable, Equatable {
    /// Where `agy` keeps its token relative to its `$HOME` (file-based storage, used whenever there
    /// is no D-Bus session bus, as in every container).
    public static let tokenRelativePath = ".gemini/antigravity-cli/antigravity-oauth-token"
    /// The directory holding the token, relative to `$HOME`.
    public static let tokenDirectoryRelativePath = ".gemini/antigravity-cli"

    /// `<data root>/agent-auth/antigravity`.
    public let root: String

    public init(root: String) { self.root = root }

    /// The store under Nucleic's data root.
    public static var standard: AntigravitySignInStore {
        AntigravitySignInStore(
            root: NucleicPaths.dataRoot
                .appendingPathComponent("agent-auth", isDirectory: true)
                .appendingPathComponent("antigravity", isDirectory: true).path)
    }

    /// `agy`'s `$HOME` during sign-in and sign-out.
    public var home: String { (root as NSString).appendingPathComponent("home") }
    /// The directory `agy` writes its token into; this is what Antigravity containers mount.
    public var tokenDirectory: String {
        (home as NSString).appendingPathComponent(Self.tokenDirectoryRelativePath)
    }
    /// The token file `agy` writes. Its existence is the "signed in" signal; never opened.
    public var tokenPath: String { (home as NSString).appendingPathComponent(Self.tokenRelativePath) }
    /// Helpers placed on `agy`'s `PATH` during sign-in (the `xdg-open` stand-in).
    public var binDirectory: String { (root as NSString).appendingPathComponent("bin") }
    /// Where the `xdg-open` stand-in writes the URL `agy` asked to open.
    public var openRequestDirectory: String { (root as NSString).appendingPathComponent("open") }
    public var openRequestPath: String {
        (openRequestDirectory as NSString).appendingPathComponent("url")
    }

    /// True when `agy` has a stored sign-in here. Existence only: the file is never read.
    public var isSignedIn: Bool {
        var info = stat()
        return lstat(tokenPath, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// Create the store's directories (owner-only) and write the `xdg-open` stand-in. Idempotent.
    public func prepare() throws {
        let fm = FileManager.default
        for dir in [root, home, tokenDirectory, binDirectory, openRequestDirectory] {
            try fm.createDirectory(
                atPath: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        }
        let opener = (binDirectory as NSString).appendingPathComponent("xdg-open")
        try Data(Self.openerScript(requestPath: openRequestPath).utf8)
            .write(to: URL(fileURLWithPath: opener), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener)
    }

    /// The `xdg-open` stand-in placed first on `agy`'s `PATH` (and named by `$BROWSER`) during
    /// sign-in: it records the one URL `agy` asks to open, and the host opens it on the Mac after
    /// checking it (``AntigravitySignInURL/callbackPort(forAuthorizationURL:)``).
    static func openerScript(requestPath: String) -> String {
        """
        #!/bin/sh
        # Nucleic: hand the URL agy asks to open to the Mac, which opens it in the default browser.
        umask 077
        printf '%s\\n' "$1" > '\(requestPath).tmp' && mv -f '\(requestPath).tmp' '\(requestPath)'

        """
    }
}

/// Checks on the URL `agy` asks to open during sign-in.
public enum AntigravitySignInURL {
    /// The loopback port of `agy`'s callback listener, when `url` is a Google OAuth authorization
    /// URL whose `redirect_uri` is `http://localhost:<port>/…` or `http://127.0.0.1:<port>/…`.
    /// Anything else returns nil, and the host then neither opens it nor relays a port.
    public static func callbackPort(forAuthorizationURL url: URL) -> UInt16? {
        guard url.scheme == "https", url.host?.lowercased() == "accounts.google.com",
            url.path.hasPrefix("/o/oauth2/"),
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
            let redirectURL = URL(string: redirect), redirectURL.scheme == "http",
            let host = redirectURL.host?.lowercased(), host == "localhost" || host == "127.0.0.1",
            let port = redirectURL.port, (1024...65535).contains(port)
        else { return nil }
        return UInt16(port)
    }
}

/// The in-container half of the callback relay: connects to `agy`'s loopback listener and carries
/// bytes as base64 lines (stdin to the socket, the socket to stdout), so the line-oriented exec
/// stream can carry an HTTP exchange intact. Prints `EOF` when the socket closes.
public enum AntigravityCallbackBridge {
    public static let endOfStream = "EOF"

    /// `node -e <script> <port>`; the sandbox images ship Node.
    public static func argv(port: UInt16) -> [String] { ["node", "-e", script, String(port)] }

    static let script = """
        const net = require('net'); const readline = require('readline');
        const sock = net.connect(Number(process.argv[1]), '127.0.0.1');
        sock.on('data', d => process.stdout.write(d.toString('base64') + '\\n'));
        const done = () => { process.stdout.write('EOF\\n', () => process.exit(0)); };
        sock.on('end', done); sock.on('error', done); sock.on('close', done);
        const rl = readline.createInterface({ input: process.stdin });
        rl.on('line', l => { if (l.length) sock.write(Buffer.from(l, 'base64')); });
        rl.on('close', () => sock.end());
        """
}

/// Points a session's `agy` token entry at the store.
enum AntigravitySessionLink {
    enum Outcome: Equatable { case linked, alreadyLinked, refused }

    /// Make `<home>/.gemini/antigravity-cli/antigravity-oauth-token` a symlink to `storeTokenPath`.
    ///
    /// The two directories must be real directories (by `lstat`, created when absent); a link at
    /// either is refused, since the container can write the home. Whatever sits at the token entry
    /// (a copy `agy` rewrote there, a link elsewhere) is unlinked without being opened, so every
    /// turn reads the store's current sign-in and a sign-out in Settings reaches every session.
    static func link(inHome home: String, storeTokenPath: String) -> Outcome {
        var path = home
        for component in AntigravitySignInStore.tokenDirectoryRelativePath.split(separator: "/") {
            path = (path as NSString).appendingPathComponent(String(component))
            var info = stat()
            if lstat(path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else { return .refused }
            } else if mkdir(path, 0o700) != 0 {
                return .refused
            }
        }
        let entry = (home as NSString).appendingPathComponent(AntigravitySignInStore.tokenRelativePath)
        var info = stat()
        if lstat(entry, &info) == 0 {
            if (info.st_mode & S_IFMT) == S_IFLNK,
                let target = try? FileManager.default.destinationOfSymbolicLink(atPath: entry),
                target == storeTokenPath
            {
                return .alreadyLinked
            }
            guard (info.st_mode & S_IFMT) != S_IFDIR, unlink(entry) == 0 else { return .refused }
        }
        return symlink(storeTokenPath, entry) == 0 ? .linked : .refused
    }
}

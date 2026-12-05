import Foundation
import HydrangeaProtocol

/// Repo-shape facts that make a project ineligible for session transfer (mesh P5). Each maps to
/// a typed `TransferRejectReason` so the user sees why a session can't move.
public struct RepoTransferShape: Sendable, Equatable {
    public var isShallow: Bool
    public var isPartialClone: Bool
    public var hasSubmodules: Bool
    public var usesLFS: Bool

    public init(isShallow: Bool = false, isPartialClone: Bool = false,
                hasSubmodules: Bool = false, usesLFS: Bool = false) {
        self.isShallow = isShallow
        self.isPartialClone = isPartialClone
        self.hasSubmodules = hasSubmodules
        self.usesLFS = usesLFS
    }

    /// The reject reason for this shape, or nil if the repo is transferable.
    public var rejectReason: TransferRejectReason? {
        if isShallow { return .shallowRepo }
        if isPartialClone { return .partialClone }
        if hasSubmodules { return .submoduleRepo }
        if usesLFS { return .lfsRepo }
        return nil
    }
}

/// Read-only git probes for transfer eligibility + destination project matching. Uses the same
/// `GitRunner` as `GitWorktreeManager`; these are all cheap queries, so they don't need the
/// structural lock.
public struct TransferGitProbe: Sendable {
    private let git: GitRunner
    public init(git: GitRunner = GitRunner()) { self.git = git }

    /// Probe a repo's shape for transfer-blocking features.
    public func repoShape(rootPath: String) async throws -> RepoTransferShape {
        var shape = RepoTransferShape()

        let shallow = try? await git.checked(["rev-parse", "--is-shallow-repository"], in: rootPath)
        shape.isShallow = (shallow == "true")

        // Partial (filtered/promisor) clone: a filter spec or a promisor remote.
        if let filter = try? await git.run(
            ["config", "--get", "remote.origin.partialclonefilter"], in: rootPath), filter.ok,
           !filter.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            shape.isPartialClone = true
        }
        if !shape.isPartialClone,
           let promisor = try? await git.run(
            ["config", "--get-regexp", #"remote\..*\.promisor"#], in: rootPath), promisor.ok,
           !promisor.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            shape.isPartialClone = true
        }

        // Submodules: a tracked .gitmodules at the repo root.
        shape.hasSubmodules = FileManager.default.fileExists(
            atPath: (rootPath as NSString).appendingPathComponent(".gitmodules"))

        // Git LFS: a root .gitattributes wiring the lfs filter.
        shape.usesLFS = Self.attributesUseLFS(rootPath: rootPath)
        return shape
    }

    /// Whether `<rootPath>/.gitattributes` wires the lfs filter. Round 6j (F-2, H3-D200; j-transfer-fifo): the file is
    /// read by the bounded (1 MiB), non-blocking, regular-file-only reader; a FIFO named `.gitattributes` is refused
    /// before it is opened and means "no LFS" here (`String(contentsOfFile:)` waited for a writer on a cooperative
    /// thread), as does a missing, unreadable, oversized or non-UTF-8 file.
    static func attributesUseLFS(rootPath: String) -> Bool {
        let attrs = (rootPath as NSString).appendingPathComponent(".gitattributes")
        guard let data = try? HostFileReads.readRegularFile(atPath: attrs, limit: 1 << 20),
              let contents = String(data: data, encoding: .utf8)
        else { return false }
        return contents.contains("filter=lfs")
    }

    /// The repo's identity for destination project matching: the root (parentless) commit SHA
    /// and the normalized `origin` remote. Either may be nil (a repo with no remote, or a shallow
    /// repo whose root isn't present).
    public func repoIdentity(rootPath: String) async throws -> (rootCommitSHA: String?, normalizedRemote: String?) {
        let root = try? await git.checked(
            ["rev-list", "--max-parents=0", "HEAD"], in: rootPath)
        // Multiple root commits (merged histories) — take the first, deterministically.
        let rootSHA = root?.split(whereSeparator: \.isNewline).map(String.init).sorted().first

        // H3 landing 1b (the origin pin): a project with a pin is identified by the pin's address, so a sandboxed project's
        // identity does not go blank when its profile carries no remote (identity only, never a destination).
        var remote: String?
        if let pin = HostGitOriginPinRegistry.shared.pushPin(forRoot: rootPath) {
            return (rootSHA, Self.normalizedRemote(pin.fetchURL))
        }
        // A project the pin governs that has none yet: the repository's own `origin`, read as DATA (the profile builder's
        // capture, the plain name `origin`, its password dropped), for IDENTITY ONLY: matching a seed or a peer's request
        // to this project (`AppStore.projectMatching(remote:)`), never a destination of any network call. The profile
        // itself shows such a location no remote, so `remote get-url` would answer nothing.
        if HostGitOriginPinRules.governs(root: rootPath) {
            let remotes = await HostGitReadRepository.repositoryRemotes(root: rootPath, trust: HostGitTrust.current)
            if let address = remotes.first(where: { $0.isNamedOrigin })?.dataAddress, !address.isEmpty {
                return (rootSHA, Self.normalizedRemote(address))
            }
            return (rootSHA, nil)
        }
        if let url = try? await git.run(["remote", "get-url", "origin"], in: rootPath), url.ok {
            let trimmed = url.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            // Round 6f (D-1, the package's h3-sdk-fix-6-r2 F-1): a URL that cannot be normalised without the risk of
            // keeping a secret (a query, a fragment, a password) gives no remote, never a best guess.
            if !trimmed.isEmpty { remote = Self.normalizedRemote(trimmed) }
        }
        return (rootSHA, remote)
    }

    /// Normalize a git remote URL to a scheme/credential-free `host/path` form so the same repo
    /// cloned over https vs ssh compares equal: strips the scheme, any `user@`, the `.git`
    /// suffix and a trailing slash, and lowercases. `git@github.com:me/Proj.git` and
    /// `https://github.com/me/proj/` both become `github.com/me/proj`.
    ///
    /// Round 6f (D-1, ported from the package's h3-sdk-fix-6-r2, review sdk-3 F-1): `normalizedRemote(_:)`'s result, or
    /// the empty string where that is nil (a URL that cannot be normalised without the risk of keeping a secret).
    public static func normalizeRemote(_ raw: String) -> String {
        normalizedRemote(raw) ?? ""
    }

    // MARK: Round 6f (D-1): copied verbatim from hydrangea/Sources/HydrangeaCore/Support/TransferGit.swift

    /// h3-sdk-fix-6-r2 (review sdk-3 F-1): the normalised remote that every manifest sends to peers
    /// (`HydrangeaManifest.ProjectRef.normalizedRemote`) and the shared settings use as a key, built from the host (port
    /// kept, as before) and the path ONLY, cut on BYTES (never on grapheme clusters; percent-encoding is not decoded).
    /// Nil, never a best guess, for anything it cannot take apart safely; the caller then treats the project as one with
    /// no remote.
    ///
    /// - `<scheme>://[<userinfo>@]<host>[:<port>]<path>` (`ssh`, `git`, `http`, `https`, `ftp`, any well-formed
    ///   scheme): the authority ends at the first `/`; everything up to and including its LAST `@` goes (a password may
    ///   hold a bare `@`); the path is cut at its first `?` or `#` (a query or a fragment may hold a token). Nil when the
    ///   authority holds a `?` or `#`, the host is empty or not one name, the part after a host's `:` is not digits (a
    ///   `user:password` with no `@`), or the path, query or fragment holds an `@` (`https://user:12/34@host/r`,
    ///   `https://user:12/34?x@host/r`: a password with a `/`, `?` or `#`).
    ///   Round 6h (the package's h3-sdk-fix-8, S7-1): every check runs on the bytes BEFORE the path is cut; nil also for
    ///   a control byte, DEL, `\` or a space anywhere in the value, and for a `%` or `\` in the host (a `%` there would be
    ///   an encoded userinfo).
    /// - `file://[<authority>]<path>`: as above, but the host may be empty and a space in the path is kept; an `@` in its
    ///   authority gives nil (`file` has no userinfo); a `?` or `#` in the path gives nil (it is a folder name there, and
    ///   cutting would make two folders compare equal).
    /// - scp-like `[<user>@]<host>:<path>` (no `://`, a `:` before the first `/`, more than one byte before it): the user
    ///   goes through the last `@` before the `:`; nil when an `@` follows the first `:` before the first `/`
    ///   (`user:token@host:path`), a `[`, a space or a second `:` right after the first one (`<transport>::<address>`)
    ///   is met, or the host is empty. With a user the result is `<host>/<path>`, without one `<host>:<path>` (both as
    ///   before, so peers on an older build compare equal); the path is cut at its first `?` or `#`.
    /// - anything else (a local path): kept whole (before, everything up to its first `@` was dropped); nil when it holds
    ///   a `?` or `#`.
    /// Then, as before: a trailing `.git` dropped, then trailing `/`, then lower-cased. Surrounding ASCII white space is
    /// trimmed; any other control byte gives nil. Honest URLs (no query, fragment or `@` beyond a user) give exactly the
    /// old result.
    /// Round 6g (review RD, RD6f-9 a), what still reaches peers: a token in the URL's PATH is kept (only the userinfo,
    /// the query and the fragment are cut); percent-encoded `?`, `#` and `@` (`%3F`, `%23`, `%40`) are not decoded, so
    /// they are neither cut nor refused (`https://host/r%3Ftoken=…` is sent as it is); and a local path is sent whole
    /// (with the user's folder names in it).
    static func normalizedRemote(_ raw: String) -> String? {
        let slash = UInt8(ascii: "/"), colon = UInt8(ascii: ":"), at = UInt8(ascii: "@")
        let question = UInt8(ascii: "?"), hash = UInt8(ascii: "#"), space = UInt8(ascii: " ")
        func isWhite(_ byte: UInt8) -> Bool { byte == space || (0x09...0x0D).contains(byte) }
        var whole = Array(raw.utf8)[...]
        while let first = whole.first, isWhite(first) { whole = whole.dropFirst() }
        while let last = whole.last, isWhite(last) { whole = whole.dropLast() }
        let s = Array(whole)
        guard !s.isEmpty, !s.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }
        func cutAtQueryOrFragment(_ part: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
            part.firstIndex(where: { $0 == question || $0 == hash }).map { part[..<$0] } ?? part
        }

        var result: [UInt8]
        if let separator = Self.firstIndex(of: Array("://".utf8), in: s) {
            let scheme = s[..<separator]
            guard Self.isScheme(scheme) else { return nil }
            let isFile = scheme.count == 4 && scheme.elementsEqual("file".utf8, by: { Self.lower($0) == $1 })
            // Round 6h (the package's h3-sdk-fix-8, review sdk-4 S7-1): every check runs on the bytes BEFORE anything
            // is cut. 1: no control byte, DEL or backslash anywhere (a reader may take `\` for `/`); no space either,
            // except in a folder name of a `file` URL.
            let backslash = UInt8(ascii: "\\")
            guard !s.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == backslash || ($0 == space && !isFile) })
            else { return nil }
            let rest = s[(separator + 3)...]
            let authorityEnd = rest.firstIndex(of: slash) ?? rest.endIndex
            let authority = rest[..<authorityEnd]
            guard !authority.contains(question), !authority.contains(hash) else { return nil }
            let hostPort = authority.lastIndex(of: at).map { authority[($0 + 1)...] } ?? authority
            let fullPath = rest[authorityEnd...]
            if isFile {
                // `file` has no userinfo: an `@` in its authority refuses; in its path it is a folder name.
                guard !authority.contains(at), hostPort.isEmpty || Self.isHostPort(hostPort),
                    !fullPath.contains(question), !fullPath.contains(hash)
                else { return nil }
                result = Array(hostPort) + Array(fullPath)
            } else {
                // 3: an `@` ANYWHERE after the authority (path, query, fragment) refuses, checked on the whole tail
                // BEFORE the cut: it can only end a userinfo whose password holds `/`, `?` or `#`
                // (`https://user:12/34?x@host/r`).
                guard !fullPath.contains(at), Self.isHostPort(hostPort) else { return nil }
                let path = cutAtQueryOrFragment(fullPath)
                result = Array(hostPort) + Array(path)
            }
        } else if let firstColon = s.firstIndex(of: colon),
            firstColon < (s.firstIndex(of: slash) ?? s.endIndex), firstColon > 1
        {
            // scp-like (git's rule: a `:` before the first `/`; one byte before it is a drive letter: a local path).
            let headEnd = s.firstIndex(of: slash) ?? s.endIndex
            guard !s[firstColon..<headEnd].contains(at), !s[..<headEnd].contains(UInt8(ascii: "[")),
                firstColon + 1 >= s.endIndex || s[firstColon + 1] != colon
            else { return nil }
            let userHost = s[..<firstColon]
            let userEnd = userHost.lastIndex(of: at)
            let host = userEnd.map { userHost[($0 + 1)...] } ?? userHost
            guard !host.isEmpty, !host.contains(space) else { return nil }
            let path = cutAtQueryOrFragment(s[(firstColon + 1)...])
            result = Array(host) + [userEnd == nil ? colon : slash] + Array(path)
        } else {
            guard !s.contains(question), !s.contains(hash) else { return nil }
            result = s
        }

        let suffix = Array(".git".utf8)
        if result.count >= suffix.count, result.suffix(suffix.count).elementsEqual(suffix) {
            result.removeLast(suffix.count)
        }
        while result.last == slash { result.removeLast() }
        guard !result.isEmpty else { return nil }
        // Lower-cased as a string, as before (`String.lowercased()`), so non-ASCII names compare as they did; every cut
        // above was at an ASCII byte, so `result` is still valid UTF-8.
        return String(decoding: result, as: UTF8.self).lowercased()
    }

    private static func lower(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }

    /// RFC 3986's scheme: a letter, then letters, digits, `+`, `-` or `.`.
    private static func isScheme(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard let first = bytes.first, (0x61...0x7A).contains(lower(first)) else { return false }
        return bytes.allSatisfy { byte in
            (0x61...0x7A).contains(lower(byte)) || (0x30...0x39).contains(byte) || byte == 0x2B || byte == 0x2D
                || byte == 0x2E
        }
    }

    /// One host name (no `@`, `/`, `:`, `[`, `]`, space, `?`, `#`, `\` or `%`; a `%` there would be an encoded
    /// userinfo), or a bracketed IPv6 literal, then an optional `:<digits>` port (digits only: `user:password` with no
    /// `@` is no host).
    private static func isHostPort(_ bytes: ArraySlice<UInt8>) -> Bool {
        var host = bytes
        var port: ArraySlice<UInt8> = []
        if bytes.first == UInt8(ascii: "[") {
            guard let close = bytes.firstIndex(of: UInt8(ascii: "]")), close > bytes.startIndex + 1 else { return false }
            let after = bytes[(close + 1)...]
            if let first = after.first {
                guard first == UInt8(ascii: ":") else { return false }
                port = after.dropFirst()
            }
            host = bytes[(bytes.startIndex + 1)..<close]
            guard host.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains(lower($0)) || $0 == 0x3A || $0 == 0x2E })
            else { return false }
        } else {
            if let portColon = bytes.firstIndex(of: UInt8(ascii: ":")) {
                host = bytes[..<portColon]
                port = bytes[(portColon + 1)...]
            }
            let forbidden: Set<UInt8> = [0x40, 0x2F, 0x3A, 0x5B, 0x5D, 0x20, 0x3F, 0x23, 0x5C, 0x25]
            guard !host.isEmpty, !host.contains(where: { forbidden.contains($0) }) else { return false }
        }
        return port.allSatisfy { (0x30...0x39).contains($0) }
    }

    /// The first index of `needle` in `haystack`, by bytes.
    private static func firstIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for start in 0...(haystack.count - needle.count)
        where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return start
        }
        return nil
    }
}

// Extraction shim: replaces Sources/NucleicCore/Transfer/TransferGit.swift for the standalone package.
import Foundation
import HydrangeaProtocol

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
}

public struct TransferGitProbe: Sendable {
    private let git: GitRunner
    public init(git: GitRunner = GitRunner()) { self.git = git }

    /// Probe a repo's shape for transfer-blocking features.
    ///
    /// h3-sdk-fix-7 (B-8, C-1): its three git reads (`rev-parse`, two `config --get…`) run without the profile as inert
    /// queries (`config` with `--no-includes` and `--no-pager`); the runner bounds each at 30 s and refuses one that
    /// needs longer (`readTimedOut`), which here reads as "not shallow / not partial" like any failed read.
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
        let attrs = (rootPath as NSString).appendingPathComponent(".gitattributes")
        if let contents = try? String(contentsOfFile: attrs, encoding: .utf8) {
            shape.usesLFS = contents.contains("filter=lfs")
        }
        return shape
    }

    /// The repo's identity for destination project matching: the root (parentless) commit SHA
    /// and the normalized `origin` remote. Either may be nil (a repo with no remote, or a shallow
    /// repo whose root isn't present).
    public func repoIdentity(rootPath: String) async throws -> (rootCommitSHA: String?, normalizedRemote: String?) {
        let reads = await identityReads(rootPath: rootPath)
        return (reads.rootCommitSHA, reads.origin.rawURL.flatMap(Self.normalizedRemote))
    }

    /// What `remote get-url origin` gave (h3-sdk-fix-6-r2, review sdk-3 F-9): the URL (trimmed, raw: it may hold
    /// credentials, so it is only ever normalized (`normalizedRemote`) or stripped (`ProjectDescriptor
    /// .publishableCloneURL`), both by `HydrangeaRemoteURLBytes`'s rule for scheme URLs, never logged),
    /// git's own answer that there is no such remote (exit 2), or a failure that is no answer (the call was refused before
    /// git ran, e.g. the profile could not be built; it could not be spawned; it timed out; any other exit status).
    enum OriginRead: Equatable, Sendable {
        case url(String)
        case absent
        case failed

        var rawURL: String? {
            if case .url(let url) = self { return url }
            return nil
        }
    }

    /// The two reads `repoIdentity` makes, each with whether git really answered (h3-sdk-fix-6-r2, F-9): a caller that
    /// caches the identity caches only when `answered` is true. The root commit: exit 0 is an answer, so is any exit
    /// status git itself gave (an unborn `HEAD` exits 128); a refusal before the spawn, a spawn failure or a timeout
    /// (thrown) is not. The remote: `OriginRead`.
    func identityReads(rootPath: String) async -> (rootCommitSHA: String?, origin: OriginRead, answered: Bool) {
        var answered = true
        var rootSHA: String?
        do {
            let root = try await git.run(["rev-list", "--max-parents=0", "HEAD"], in: rootPath)
            if root.ok {
                // Multiple root commits (merged histories) — take the first, deterministically.
                rootSHA = root.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: \.isNewline).map(String.init).sorted().first
            }
        } catch {
            answered = false
        }
        let origin: OriginRead
        do {
            let url = try await git.run(["remote", "get-url", "origin"], in: rootPath)
            switch url.status {
            case 0:
                let trimmed = url.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                origin = trimmed.isEmpty ? .absent : .url(trimmed)
            case 2:
                origin = .absent   // git: "No such remote 'origin'"
            default:
                origin = .failed
            }
        } catch {
            origin = .failed
        }
        return (rootSHA, origin, answered && origin != .failed)
    }

    /// Normalize a git remote URL to a scheme/credential-free `host/path` form so the same repo
    /// cloned over https vs ssh compares equal: strips the scheme, any `user@`, the `.git`
    /// suffix and a trailing slash, and lowercases. `git@github.com:me/Proj.git` and
    /// `https://github.com/me/proj/` both become `github.com/me/proj`.
    ///
    /// h3-sdk-fix-6-r2 (review sdk-3 F-1): `normalizedRemote(_:)`'s result, or the empty string where that is nil (a URL
    /// that cannot be normalised without the risk of keeping a secret). The package itself calls `normalizedRemote`.
    public static func normalizeRemote(_ raw: String) -> String {
        normalizedRemote(raw) ?? ""
    }

    /// h3-sdk-fix-6-r2 (review sdk-3 F-1): the normalised remote that every manifest sends to peers
    /// (`HydrangeaManifest.ProjectRef.normalizedRemote`) and the shared settings use as a key, built from the host (port
    /// kept, as before) and the path ONLY, cut on BYTES (never on grapheme clusters; percent-encoding is not decoded).
    /// Nil, never a best guess, for anything it cannot take apart safely; the caller then treats the project as one with
    /// no remote.
    ///
    /// - `<scheme>://[<userinfo>@]<host>[:<port>]<path>` (`ssh`, `git`, `http`, `https`, `ftp`, any well-formed
    ///   scheme; h3-sdk-fix-7: this rule, and the `file://` one below, is `HydrangeaRemoteURLBytes.schemeURL`, which
    ///   `ProjectDescriptor.publishableCloneURL` applies too): the authority ends at the first `/`; everything up to and including its LAST `@` goes (a password may
    ///   hold a bare `@`); the path is cut at its first `?` or `#` (a query or a fragment may hold a token). Nil when the
    ///   authority holds a `?` or `#`, the host is empty or not one name, the part after a host's `:` is not digits (a
    ///   `user:password` with no `@`), or the path (before its query) holds an `@` (`https://user:12/34@host/r`, a
    ///   password with a `/`).
    /// - `file://[<authority>]<path>`: as above, but the host may be empty; a `?` or `#` in the path gives nil (it is a
    ///   folder name there, and cutting would make two folders compare equal).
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
        // h3-sdk-fix-7 (item 6, H3-D157): a `<scheme>://` value is taken apart by `HydrangeaRemoteURLBytes` (the byte
        // rule `ProjectDescriptor.publishableCloneURL` uses too); this result is its host and path, as before.
        let split = HydrangeaRemoteURLBytes.schemeURL(s)
        if case .refused = split { return nil }
        if case .parts(let parts) = split {
            result = parts.hostPort + parts.path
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

}

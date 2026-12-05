import Foundation
import HydrangeaProtocol

// H3 landing 1b, the origin pin (plan section 3.1).
//
// The rule (pin rule P-1): for a project whose repository an agent can write (its folder lies inside an agent-writable
// root), the APP, not the repository, decides where Nucleic's own pushes and fetches go. The address is recorded once, by
// the user, on this Mac; every network call of Nucleic's own git names that address instead of a remote name, and the
// runner carries no routing key from the repository, so nothing an agent writes can redirect it. Exempt projects (outside
// every agent-writable root) keep today's behaviour.

/// One pinned remote of a project. Read and written only by the app on this device; never synced, never in the
/// repository, never holding a password (pin rule P-5).
public struct HostGitOriginPin: Sendable, Equatable, Codable, Hashable {
    public enum Role: String, Sendable, Codable {
        case pushAndFetch = "push-and-fetch"
        case fetchOnly = "fetch-only"
    }

    public enum Source: String, Sendable, Codable {
        case clone, published, confirmed, edited, converted, peer
    }

    public let projectID: ProjectID
    /// `GitRemoteManager.validateName`, and none of `:`, `/`, `\` (so it can never equal an address a pinned call names).
    public var name: String
    public var role: Role
    /// Never with a password, query or fragment.
    public var fetchURL: String
    /// nil = `fetchURL`.
    public var pushURL: String?
    /// nil = git-lfs's own derivation of `fetchURL`.
    public var lfsURL: String?
    /// nil = `lfsURL`, else the derivation of `effectivePushURL`.
    public var lfsPushURL: String?
    public var source: Source
    /// `peer` only.
    public var sourceDeviceID: String?
    public var confirmedAt: Date
    public var confirmedOnDeviceID: String

    public var effectivePushURL: String { pushURL ?? fetchURL }

    public init(
        projectID: ProjectID, name: String = "origin", role: Role = .pushAndFetch, fetchURL: String,
        pushURL: String? = nil, lfsURL: String? = nil, lfsPushURL: String? = nil, source: Source,
        sourceDeviceID: String? = nil, confirmedAt: Date = Date(), confirmedOnDeviceID: String
    ) {
        self.projectID = projectID
        self.name = name
        self.role = role
        self.fetchURL = fetchURL
        self.pushURL = pushURL
        self.lfsURL = lfsURL
        self.lfsPushURL = lfsPushURL
        self.source = source
        self.sourceDeviceID = sourceDeviceID
        self.confirmedAt = confirmedAt
        self.confirmedOnDeviceID = confirmedOnDeviceID
    }
}

/// Why an address cannot be pinned (pin rule P-2, no password stored). Each case maps to one text of M104 or M105.
public enum HostGitPinnedURLProblem: String, Sendable, Equatable {
    case empty, startsWithDash, controlCharacter, localPath, fileScheme, gitProtocol, remoteHelper, unsupportedScheme,
         carriesPassword, carriesQueryOrFragment
    /// A byte at or above 0x80 (a Unicode look-alike host, a right-to-left override, a zero-width joiner), a C0 control
    /// character, DEL or a backslash: the shown form of a pinned address is plain ASCII, always (M110).
    case notPlainCharacters
    /// A `%` in the host of an address: a client decodes it (`github.com%2eevil.invalid` is `github.com.evil.invalid`), so the
    /// host as drawn is not the host that is contacted. The host must be written plainly (M114). A `%` in a user name stays.
    case hostNotPlain
}

public enum HostGitOriginPinRules {
    // MARK: - What may be pinned

    /// nil when `url` may be pinned. By bytes; pure. Accepted: `https://`, `http://`, `ssh://`, and git's scp-like form
    /// `[user@]host:path`. Refused: nothing, a leading `-`, control characters or spaces, a path, `file://`, `git://`,
    /// `<helper>::...`, any other scheme, a host that is empty or starts with `-`, a password, a query or a fragment.
    ///
    /// Plain characters only: a byte at or above 0x80, a C0 control, DEL or a backslash is refused (`notPlainCharacters`),
    /// so a host written with look-alike letters, a bidirectional override or a zero-width character never reaches a pin
    /// or a text; an internationalised host is written in its ASCII form (an `xn--` name). On `http` and `https` a user
    /// name with the shape of a token is a secret like a password (`isSecretShapedUser`).
    public static func problem(with url: String) -> HostGitPinnedURLProblem? {
        let bytes = Array(url.utf8)
        if bytes.isEmpty { return .empty }
        if bytes.contains(where: { $0 < 0x20 || $0 >= 0x7F || $0 == UInt8(ascii: "\\") }) { return .notPlainCharacters }
        if bytes[0] == UInt8(ascii: "-") { return .startsWithDash }
        if bytes.contains(0x20) { return .controlCharacter }
        if let split = schemeSplit(url) {
            return problemOfSchemeURL(scheme: split.scheme, rest: split.rest)
        }
        // `ext::sh -c ...` and every `<helper>::<address>`.
        if url.contains("::") { return .remoteHelper }
        return problemOfPlainForm(url)
    }

    /// `url` without its password, the user name kept, for the sheet's "use it without the password" offer; nil when the
    /// result would still have a problem. An address that already has none is returned unchanged.
    public static func withoutPassword(_ url: String) -> String? {
        let cleaned: String
        if let split = schemeSplit(url) {
            let (authority, remainder) = splitAuthority(split.rest)
            if let at = authority.lastIndex(of: "@") {
                let userinfo = authority[authority.startIndex..<at]
                let hostPart = authority[authority.index(after: at)...]
                var user = userinfo.firstIndex(of: ":").map { String(userinfo[userinfo.startIndex..<$0]) } ?? String(userinfo)
                // A user name with the shape of a token is dropped with the password (http and https only).
                if split.scheme != "ssh", isSecretShapedUser(user) { user = "" }
                let userPart = user.isEmpty ? "" : user + "@"
                cleaned = split.rawScheme + "://" + userPart + hostPart + remainder
            } else {
                cleaned = url
            }
        } else if let colon = url.firstIndex(of: ":"), url.firstIndex(of: "/").map({ colon < $0 }) ?? true {
            // scp-like: `user:password@host:path` reads as host `user` and a path holding an `@`.
            let head = url[url.startIndex..<colon]
            let tail = url[url.index(after: colon)...]
            let firstSlash = tail.firstIndex(of: "/") ?? tail.endIndex
            if !head.contains("@"), let at = tail[tail.startIndex..<firstSlash].lastIndex(of: "@") {
                let hostAndPath = tail[tail.index(after: at)...]
                cleaned = String(head) + "@" + hostAndPath
            } else {
                cleaned = url
            }
        } else {
            cleaned = url
        }
        return problem(with: cleaned) == nil ? cleaned : nil
    }

    /// Whether `user` (the part before `@` of an `http` or `https` address) has the shape of a token: a known prefix
    /// (`ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `github_pat_`, `glpat-`), more than 39 characters, or one of the names that
    /// only ever accompany a token (`x-access-token`, `oauth2`, `x-token-auth`). A plain user name is kept: people select
    /// accounts with it. Pure; compared without regard to case.
    public static func isSecretShapedUser(_ written: String) -> Bool {
        // A client decodes a percent-encoded user name before use (`%67hp_…` is `ghp_…`), so the decoded name is judged.
        let user = percentDecoded(written)
        if user.count > 39 { return true }
        let lower = user.lowercased()
        for prefix in ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-"] where lower.hasPrefix(prefix) {
            return true
        }
        return ["x-access-token", "oauth2", "x-token-auth"].contains(lower)
    }

    /// `url` with the password and a token-shaped user name taken out, for EVERY scheme and kind of address (the clone's
    /// own `origin` written by Convert holds repository data, which must carry no secret whatever its kind: a `git://`
    /// address, `<helper>::https://user:token@…`, a folder). ssh user names stay. The userinfo is cut by bytes, whatever
    /// else is wrong with the address (a non-ASCII byte, an empty path, a query): the scp-like `user:password@host:path`
    /// loses its password as every other form does, never through a validity check that could return the address as it was.
    public static func withoutSecrets(_ url: String) -> String {
        guard let marker = url.range(of: "://") else {
            // scp-like: `user:password@host:path` reads as head `user` and a tail whose first segment holds an `@`.
            guard let colon = url.firstIndex(of: ":"), url.firstIndex(of: "/").map({ colon < $0 }) ?? true else { return url }
            let head = url[url.startIndex..<colon]
            let tail = url[url.index(after: colon)...]
            let firstSlash = tail.firstIndex(of: "/") ?? tail.endIndex
            guard !head.contains("@"), let at = tail[tail.startIndex..<firstSlash].lastIndex(of: "@") else { return url }
            return String(head) + "@" + tail[tail.index(after: at)...]
        }
        let prefix = String(url[url.startIndex..<marker.lowerBound])
        let scheme = (prefix.components(separatedBy: "::").last ?? prefix).lowercased()
        let (authority, remainder) = splitAuthority(String(url[marker.upperBound...]))
        guard let at = authority.lastIndex(of: "@") else { return url }
        let userinfo = authority[authority.startIndex..<at]
        var user = userinfo.firstIndex(of: ":").map { String(userinfo[userinfo.startIndex..<$0]) } ?? String(userinfo)
        if !scheme.contains("ssh"), isSecretShapedUser(user) { user = "" }
        let host = authority[authority.index(after: at)...]
        return prefix + "://" + (user.isEmpty ? "" : user + "@") + host + remainder
    }

    /// What a repository's own configuration may be given as an address (Convert's `origin`): `url` without any secret
    /// (`withoutSecrets`), and only when that has NO problem at all. An address with any problem other than carrying a secret
    /// (a folder, `file://`, `git://`, a helper, a query, a non-plain character, a host that is not plain) is written nowhere:
    /// nil. Pure.
    public static func writableAddress(_ url: String) -> String? {
        let stripped = withoutSecrets(normalized(url))
        return problem(with: stripped) == nil ? stripped : nil
    }

    /// The most characters of an address that `shownForm` draws; a longer one is cut with "…". The ONE place the limit is
    /// stated: `shownForm` cuts at it, and an address the sheet cannot draw in full (`shownFormFits`) is never offered.
    public static let shownFormLimit = 200

    /// Whether `url`'s shown form is drawn whole (not cut at `shownFormLimit`, and not "this address").
    public static func shownFormFits(_ url: String) -> Bool {
        let shown = shownForm(url)
        return shown != "this address" && shown.count <= shownFormLimit && !shown.hasSuffix("…")
    }

    /// `text` with every `%XX` (two hex digits) replaced by its byte, as a client decodes a user name; bytes that do not
    /// form valid UTF-8 are kept encoded. Pure.
    static func percentDecoded(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        var index = 0
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
            default: return nil
            }
        }
        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count, let high = hex(bytes[index + 1]),
               let low = hex(bytes[index + 2])
            {
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(bytes[index])
                index += 1
            }
        }
        return String(bytes: out, encoding: .utf8) ?? text
    }

    /// The scheme of a `scheme://` address in lower case (the rest as it is); `url` unchanged when it has none. Applied
    /// before an address is validated and stored: `HTTPS://…` is accepted by the rules but git refuses its transport
    /// name, so such a pin could never work.
    public static func normalized(_ url: String) -> String {
        guard let split = schemeSplit(url), split.rawScheme != split.scheme else { return url }
        return split.scheme + "://" + split.rest
    }

    /// A pin read from the store (or made by any path), validated again by the rules a new one goes through: its scheme
    /// lower-cased, and every address in it (fetch, push, the two Git LFS ones) free of any problem. nil when one has
    /// one, which counts as no pin (fail closed).
    public static func validated(_ pin: HostGitOriginPin) -> HostGitOriginPin? {
        var pin = pin
        pin.fetchURL = normalized(pin.fetchURL)
        pin.pushURL = pin.pushURL.map(normalized)
        pin.lfsURL = pin.lfsURL.map(normalized)
        pin.lfsPushURL = pin.lfsPushURL.map(normalized)
        let addresses = [pin.fetchURL] + [pin.pushURL, pin.lfsURL, pin.lfsPushURL].compactMap { $0 }
        guard addresses.allSatisfy({ problem(with: $0) == nil }) else { return nil }
        return pin
    }

    // MARK: - What is shown

    /// The form every text shows: `ProjectDescriptor.publishableCloneURL(url)` (no user-info, query, fragment), or the same
    /// for an `http://` address (which that function refuses), or "this address". Never a raw URL; at most 200 characters.
    public static func shownForm(_ url: String) -> String {
        // Plain ASCII, always: an address with any other byte (or a backslash) is never drawn.
        if url.utf8.contains(where: { $0 < 0x20 || $0 >= 0x7F || $0 == UInt8(ascii: "\\") }) { return "this address" }
        if let published = ProjectDescriptor.publishableCloneURL(url) { return bounded(published) }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let split = schemeSplit(trimmed), split.scheme == "http",
           !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0 == " " })
        {
            let (authority, remainder) = splitAuthority(split.rest)
            let hostPart = authority.lastIndex(of: "@").map { String(authority[authority.index(after: $0)...]) } ?? authority
            let path = remainder.firstIndex(where: { $0 == "?" || $0 == "#" }).map { String(remainder[remainder.startIndex..<$0]) }
                ?? remainder
            if !hostPart.isEmpty, path.count > 1 { return bounded(split.rawScheme + "://" + hostPart + path) }
        }
        return "this address"
    }

    /// The host alone (the bold part of M100 and M102), lowercased; nil when none can be parsed.
    public static func shownHost(_ url: String) -> String? {
        let shown = shownForm(url)
        guard shown != "this address" else { return nil }
        let host: Substring
        if let split = schemeSplit(shown) {
            let (authority, _) = splitAuthority(split.rest)
            let afterUser = authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority[...]
            host = hostWithoutPort(afterUser)
        } else if let colon = shown.firstIndex(of: ":") {
            let head = shown[shown.startIndex..<colon]
            host = head.lastIndex(of: "@").map { head[head.index(after: $0)...] } ?? head
        } else {
            return nil
        }
        return host.isEmpty ? nil : host.lowercased()
    }

    // MARK: - git-lfs's endpoint

    /// git-lfs's own endpoint for a clone URL (`NewEndpointFromCloneURL`): https and http strip one trailing `/` and append
    /// `.git` unless the path already ends in it, then `/info/lfs`. An ssh or scp-like address is passed to `lfs.url` as it
    /// is (git-lfs's `NewEndpoint` accepts both and then speaks `git-lfs-authenticate` over ssh), the form proof row R10
    /// establishes. nil for anything else.
    static func derivedLFSEndpoint(for url: String) -> String? {
        if let split = schemeSplit(url) {
            switch split.scheme {
            case "https", "http":
                var text = url
                if text.hasSuffix("/") { text.removeLast() }
                let last = text.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
                text += last.hasSuffix(".git") ? "/info/lfs" : ".git/info/lfs"
                return text
            case "ssh":
                return url
            default:
                return nil
            }
        }
        return problem(with: url) == nil ? url : nil
    }

    // MARK: - Operands

    /// A repository operand that is an address, not a remote name: a scheme `x://` or git's scp-like form (a `:` before any
    /// `/`). A name (`origin`, `a/b`), a path (`./x`, `/x`) and a `<helper>::` form are not. Pure.
    ///
    /// A single-letter host (`c:x`) is decided as git's `url_is_local_not_ssh` decides it on this platform (no drive-letter
    /// rule): it is an address (an ssh host `c`). The pin's own rule refuses such an address (`problem(with:)`), so the
    /// callers of the app never name one.
    static func isURLShaped(_ operand: String) -> Bool {
        guard let first = operand.utf8.first, first != UInt8(ascii: "-"), first != UInt8(ascii: "/"),
              first != UInt8(ascii: ".")
        else { return false }
        if operand.contains("::") { return false }
        if schemeSplit(operand) != nil { return true }
        guard let colon = operand.firstIndex(of: ":"), colon != operand.startIndex else { return false }
        if let slash = operand.firstIndex(of: "/"), slash < colon { return false }
        return true
    }

    // MARK: - Which repositories the pin governs

    /// THE one question, asked by the runner (`prepare`, the profile builder, the LFS step) and by every call site: does the
    /// pin govern this repository? Yes when an agent can write its settings: the location lies inside an agent-writable root
    /// of `trust` (or an earlier resolve of this process found it there) and the repository is not exempt. No otherwise:
    /// a repository outside every root, recorded as a project (exempt) or not recorded at all, is not one an agent's
    /// container can mount, so its own remotes are the owner's and keep working as plain git reads them.
    /// `keepsRepositoryPrograms` is the caller's exemption answer (`HostGitTrustSnapshot.keepsRepositoryPrograms`).
    static func governs(
        location: HostGitLocation, keepsRepositoryPrograms: Bool, trust: HostGitTrustSnapshot
    ) -> Bool {
        #if DEBUG
        if testIgnoresThePin { return false }
        #endif
        return !keepsRepositoryPrograms && HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust)
    }

    /// `governs(location:keepsRepositoryPrograms:trust:)` for the repository whose work tree is `root`, as the call sites
    /// know it (a project's folder). The location is resolved as the runner resolves a known work tree; a folder the
    /// resolver cannot place (no repository, a refused layout) gets the cautious answer, `AgentWritableFolders.contains`
    /// (inside when a spelling cannot be made).
    static func governs(root: String, trust: HostGitTrustSnapshot = HostGitTrust.current) -> Bool {
        #if DEBUG
        if testIgnoresThePin { return false }
        #endif
        switch HostGitLocationResolver.checkWorkTree(root, trust: trust) {
        case .success(let location):
            return governs(
                location: location, keepsRepositoryPrograms: trust.keepsRepositoryPrograms(commonDirectory: location.commonDirectory),
                trust: trust)
        case .failure:
            return AgentWritableFolders.contains(root, trust: trust)
        }
    }

    // MARK: - The pin a call site needs

    /// A project that stops being governed (it becomes exempt: its folder moves out of every agent-writable root, or its sandbox
    /// is deleted) KEEPS its stored row: nothing deletes a pin because the project is not governed for a while. While it is
    /// not governed the pin is simply not applied (this function answers nil and the repository's own `origin` is the user's);
    /// when it becomes governed again the same pin applies again (the registry is rebuilt from the store).
    ///
    /// The pin of `project`'s push-and-fetch remote; nil for an exempt project (the call site keeps today's path); throws
    /// `HostGitOriginPinRequired` for a non-exempt project with no pin (Q1 a: the action does not run and the user is
    /// asked). Nonisolated: `SessionController` and the runner's callers have no `AppStore`.
    public static func requiredPin(
        for project: Project, action: HostGitOriginPinRequired.Action = .push
    ) throws -> HostGitOriginPin? {
        guard governs(root: project.rootPath) else { return nil }
        if let pin = HostGitOriginPinRegistry.shared.pushPin(forProject: project.id)
            ?? HostGitOriginPinRegistry.shared.pushPin(forRoot: project.rootPath)
        {
            return pin
        }
        throw HostGitOriginPinRequired(projectID: project.id, action: action)
    }

    #if DEBUG
    /// Tests only (class T of the existing suites): while true, nothing is governed by the pin, for the runner and every call
    /// site alike, so a test whose subject is other machinery (the journal, the LFS step, a notice, the checked index) runs where
    /// it always ran. The inside-root behaviour of the same calls is pinned by the OriginPin suites.
    @TaskLocal static var testIgnoresThePin = false
    #endif

    #if DEBUG
    /// Tests only: `file://` addresses may be pinned (the redirect tests push into scratch bare repositories).
    @TaskLocal static var testAllowsFileURLs = false
    #endif

    // MARK: - Parsing helpers

    /// A `scheme://rest` split. `scheme` is lowercased; `rawScheme` as written. nil when `url` has no valid scheme before
    /// the first `://`.
    private static func schemeSplit(_ url: String) -> (scheme: String, rawScheme: String, rest: String)? {
        guard let range = url.range(of: "://") else { return nil }
        let raw = String(url[url.startIndex..<range.lowerBound])
        guard let first = raw.unicodeScalars.first, first.isASCII, CharacterSet.letters.contains(first),
              raw.unicodeScalars.allSatisfy({
                  $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "+" || $0 == "-" || $0 == ".")
              })
        else { return nil }
        return (raw.lowercased(), raw, String(url[range.upperBound...]))
    }

    /// The authority (up to the first `/`, `?` or `#`) and what follows it.
    private static func splitAuthority(_ rest: String) -> (authority: String, remainder: String) {
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        return (String(rest[rest.startIndex..<end]), String(rest[end...]))
    }

    private static func hostWithoutPort(_ hostAndPort: Substring) -> Substring {
        if hostAndPort.hasPrefix("[") {
            if let close = hostAndPort.firstIndex(of: "]") { return hostAndPort[hostAndPort.startIndex...close] }
            return hostAndPort
        }
        if let colon = hostAndPort.firstIndex(of: ":") { return hostAndPort[hostAndPort.startIndex..<colon] }
        return hostAndPort
    }

    private static func bounded(_ text: String) -> String {
        text.count <= shownFormLimit ? text : String(text.prefix(shownFormLimit - 1)) + "…"
    }

    private static func problemOfSchemeURL(scheme: String, rest: String) -> HostGitPinnedURLProblem? {
        switch scheme {
        case "https", "http", "ssh":
            break
        case "file":
            #if DEBUG
            if testAllowsFileURLs, rest.hasPrefix("/"), rest.count > 1 { return nil }
            #endif
            return .fileScheme
        case "git":
            return .gitProtocol
        default:
            return .unsupportedScheme
        }
        if rest.contains("?") || rest.contains("#") { return .carriesQueryOrFragment }
        let (authority, remainder) = splitAuthority(rest)
        var hostAndPort = Substring(authority)
        if let at = authority.lastIndex(of: "@") {
            let userinfo = authority[authority.startIndex..<at]
            if userinfo.contains(":") { return .carriesPassword }
            // A token used as the user name (`https://ghp_…@github.com/…`) is a secret, as a password is.
            if scheme != "ssh", isSecretShapedUser(String(userinfo)) { return .carriesPassword }
            hostAndPort = authority[authority.index(after: at)...]
        } else if let colon = authority.lastIndex(of: ":"), !authority.hasPrefix("[") {
            // `https://user:12345/o/r` reads as host `user`, port `12345`; a port is digits only.
            let port = authority[authority.index(after: colon)...]
            if port.isEmpty || !port.allSatisfy({ $0.isASCII && $0.isNumber }) { return .carriesPassword }
        }
        let host = hostWithoutPort(hostAndPort)
        if host.isEmpty || host.hasPrefix("-") { return .unsupportedScheme }
        if host.contains("%") { return .hostNotPlain }
        if remainder.count <= 1 { return .unsupportedScheme }   // no repository path
        return nil
    }

    private static func problemOfPlainForm(_ url: String) -> HostGitPinnedURLProblem? {
        if url.hasPrefix("/") || url.hasPrefix("./") || url.hasPrefix("../") || url.hasPrefix("~") { return .localPath }
        guard let colon = url.firstIndex(of: ":") else { return .localPath }
        if let slash = url.firstIndex(of: "/"), slash < colon { return .localPath }
        if url.contains("?") || url.contains("#") { return .carriesQueryOrFragment }
        let head = url[url.startIndex..<colon]
        let tail = url[url.index(after: colon)...]
        // `user:password@host:path`: an `@` after the first `:` and before the first `/` of what follows.
        let tailSlash = tail.firstIndex(of: "/") ?? tail.endIndex
        if !head.contains("@"), tail[tail.startIndex..<tailSlash].contains("@") { return .carriesPassword }
        guard !tail.isEmpty else { return .unsupportedScheme }
        let user: Substring?
        let host: Substring
        if let at = head.lastIndex(of: "@") {
            user = head[head.startIndex..<at]
            host = head[head.index(after: at)...]
        } else {
            user = nil
            host = head
        }
        if let user, user.isEmpty { return .unsupportedScheme }
        if host.isEmpty || host.hasPrefix("-") { return .unsupportedScheme }
        if host.contains("%") { return .hostNotPlain }
        // A lone letter before the colon looks like a drive letter, not a host.
        if user == nil, host.utf8.count == 1 { return .localPath }
        return nil
    }
}

/// The test seams of `HostGitOriginPinRules` as a value, so work moved to a detached task (which inherits no task-local value)
/// sees the same ones as the test that started it. Empty in release builds, where there are no seams.
struct HostGitOriginPinTestSeams: Sendable {
    #if DEBUG
    let ignoresThePin: Bool
    let allowsFileURLs: Bool

    static var current: Self {
        Self(
            ignoresThePin: HostGitOriginPinRules.testIgnoresThePin, allowsFileURLs: HostGitOriginPinRules.testAllowsFileURLs)
    }

    func run<T>(_ body: () -> T) -> T {
        HostGitOriginPinRules.$testIgnoresThePin.withValue(ignoresThePin) {
            HostGitOriginPinRules.$testAllowsFileURLs.withValue(allowsFileURLs, operation: body)
        }
    }
    #else
    static var current: Self { Self() }
    func run<T>(_ body: () -> T) -> T { body() }
    #endif
}

/// The argv of every pinned network call (pure; plan table 1.3). Each operand follows `--end-of-options`; the callers'
/// existing `operand` rule has already refused a branch with a leading `-`.
enum HostGitOriginPinArguments {
    /// Every push the app makes at a pin passes `--no-follow-tags` (S7): the app pushes exactly the refs it names, so a
    /// repository's `push.followTags` (an agent can write it) and an agent-made annotated tag can never publish a tag
    /// at the user's repository. It covers the chat ship (`WorktreeManager.push`), the pull-request pushes
    /// (`openPullRequest`, the nvrsion promotion) and Publish to GitHub: all of them are built here. An exempt project
    /// pushes as it did.
    static func push(_ pin: HostGitOriginPin, source: String, branch: String) -> [String] {
        ["push", "--no-follow-tags", "--end-of-options", pin.effectivePushURL, "\(source):refs/heads/\(branch)"]
    }

    static func lsRemoteHead(_ pin: HostGitOriginPin, branch: String) -> [String] {
        ["ls-remote", "--heads", "--end-of-options", pin.fetchURL, "refs/heads/\(branch)"]
    }

    /// The namespace of the app's own record of "this branch is pushed at the pin". The repository's own remotes never
    /// write it. An agent can still write any ref, so this prevents confusion with the repository's own `origin` (a
    /// push or fetch of its own moving `refs/remotes/origin/<b>`), not tampering; the ship-time `ls-remote` of the
    /// pin stays the truth where the code asks it.
    static let pushedRefPrefix = "refs/nucleic/pin-pushed/"

    static func fetchBranch(_ pin: HostGitOriginPin, branch: String) -> [String] {
        ["fetch", "--end-of-options", pin.fetchURL, "+refs/heads/\(branch):refs/remotes/\(pin.name)/\(branch)",
         "+refs/heads/\(branch):\(pushedRef(branch: branch))"]
    }

    static func fetchAll(_ pin: HostGitOriginPin, prune: Bool) -> [String] {
        ["fetch"] + (prune ? ["--prune"] : [])
            + ["--end-of-options", pin.fetchURL, "+refs/heads/*:refs/remotes/\(pin.name)/*",
               "+refs/heads/*:\(pushedRefPrefix)*"]
    }

    /// The remote-tracking ref a pinned fetch fills (base resolution and the branch restore read it).
    static func trackingRef(_ pin: HostGitOriginPin, branch: String) -> String {
        "refs/remotes/\(pin.name)/\(branch)"
    }

    /// The app's "pushed at the pin" record of `branch`, written after the app's own successful push or pinned fetch.
    static func pushedRef(branch: String) -> String { pushedRefPrefix + branch }

    static func updatePushedRef(branch: String, commit: String) -> [String] {
        ["update-ref", "--no-deref", "--end-of-options", pushedRef(branch: branch), commit]
    }
}

/// The pins of this process, keyed by project, by canonical root and by the common git directory as
/// `HostGitLocationResolver.checkWorkTree(root, trust:)` spells it (the runner's `location.commonDirectory`). Filled by
/// `AppStore` only. Lock-protected and synchronous: the runner and the `nonisolated` call sites read it. A lookup that
/// finds nothing fails closed (the user is asked); only the push-and-fetch pin of a project is served.
final class HostGitOriginPinRegistry: @unchecked Sendable {
    static let shared = HostGitOriginPinRegistry()

    private struct Entry {
        let pin: HostGitOriginPin
        let canonicalRoot: String
        let commonDirectory: String?
    }

    private let lock = NSLock()
    private var byProject: [ProjectID: Entry] = [:]

    func replaceAll(_ entries: [(pin: HostGitOriginPin, canonicalRoot: String, commonDirectory: String?)]) {
        var next: [ProjectID: Entry] = [:]
        for entry in entries where entry.pin.role == .pushAndFetch {
            next[entry.pin.projectID] = Entry(
                pin: entry.pin, canonicalRoot: entry.canonicalRoot, commonDirectory: entry.commonDirectory)
        }
        lock.lock()
        byProject = next
        lock.unlock()
    }

    /// Adds or replaces one project's entry (the clone, publish, convert and peer paths, and tests).
    func set(_ pin: HostGitOriginPin, canonicalRoot: String, commonDirectory: String?) {
        guard pin.role == .pushAndFetch else { return }
        lock.lock()
        byProject[pin.projectID] = Entry(pin: pin, canonicalRoot: canonicalRoot, commonDirectory: commonDirectory)
        lock.unlock()
    }

    func remove(projectID: ProjectID) {
        lock.lock()
        byProject[projectID] = nil
        lock.unlock()
    }

    func pushPin(forRoot root: String) -> HostGitOriginPin? {
        let key = GitWorktreeManager.canonical(root)
        lock.lock()
        defer { lock.unlock() }
        return byProject.values.first { $0.canonicalRoot == key }?.pin
    }

    func pushPin(forCommonDirectory directory: String) -> HostGitOriginPin? {
        lock.lock()
        defer { lock.unlock() }
        return byProject.values.first { $0.commonDirectory == directory }?.pin
    }

    func pushPin(forProject id: ProjectID) -> HostGitOriginPin? {
        lock.lock()
        defer { lock.unlock() }
        return byProject[id]?.pin
    }

    // MARK: Posts of code that has no `AppStore` (F6)

    private var requiredHandler: (@Sendable (HostGitOriginPinRequired) -> Void)?
    private var notifiedOnce: Set<String> = []

    /// Set by `AppStore`: where a held-back automatic action of code with no store (a session's tunnel host) is posted.
    func setRequiredHandler(_ handler: (@Sendable (HostGitOriginPinRequired) -> Void)?) {
        lock.lock()
        requiredHandler = handler
        lock.unlock()
    }

    /// Posts `required` to the banner at most once per project and action (a session start asks every turn); the
    /// `AppStore` handler (or none, in a process that has no store) decides what is shown.
    func notifyRequiredOnce(_ required: HostGitOriginPinRequired) {
        lock.lock()
        let first = notifiedOnce.insert("\(required.projectID.rawValue)|\(required.action.rawValue)").inserted
        let handler = requiredHandler
        lock.unlock()
        if first { handler?(required) }
    }

    /// A pin was registered: the project's "once" is spent (a later project without a pin asks again).
    func forgetNotified(projectID: ProjectID) {
        lock.lock()
        notifiedOnce = notifiedOnce.filter { !$0.hasPrefix("\(projectID.rawValue)|") }
        lock.unlock()
    }
}

/// Thrown by a pinned call site when the project is not exempt and has no pin (Q1 a). Never thrown by the runner.
public struct HostGitOriginPinRequired: Error, Sendable, Equatable {
    public enum Action: String, Sendable {
        /// What the held-back action was: a ship's push, a fetch, the chat's pull request, the branch restore of the
        /// resuscitation fallback, the SSH tunnel's host (`tunnel`: the session start needs the pin's host).
        case push, fetch, pullRequest, restore, tunnel
    }

    public let projectID: ProjectID
    public let action: Action

    public init(projectID: ProjectID, action: Action) {
        self.projectID = projectID
        self.action = action
    }
}

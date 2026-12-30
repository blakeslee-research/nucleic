import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Session transfer Mac→Mac (mesh P5). Moves one idle session — its git branch (as a bundle),
/// its transcript, its row projection, and best-effort agent memory — from a source Mac to a
/// destination Mac over the E2EE sync channel, as a 2-phase commit that never lets the session
/// run in two places.
///
/// Wire shape: the **source acts as a client of the destination**. Source→dest verbs are
/// `ClientMsg` cases (which throw on an unknown tag, so every send is gated on the
/// destination advertising `WireCapabilities.canReceiveSessionTransfer`); dest→source replies
/// are `HostMsg` cases (forward-compatible `.unknown` fallback) that also surface as
/// `SyncClient.Event`s so the source — receiving them as a client — can observe them.
///
/// The transfer protocol has its own format version, independent of the negotiated `SyncProtocol`
/// wire dialect: the destination rejects an offer whose `formatVersion` it can't handle.
public enum SessionTransferFormat {
    public static let version = 2
}

/// Which piece of a transfer a chunk stream carries. Each item is streamed as `chunkCount`
/// ordered `transferChunk`s and verified whole against its `sha256` at the destination.
public struct TransferItemKind: RawRepresentable, Sendable, Codable, Equatable, Hashable, CaseIterable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    /// The git bundle for the session's branch (`git bundle create … <branch> ^<haveSHAs>`).
    public static let bundle = Self(rawValue: "bundle")
    /// Our append-only JSONL transcript (the UI's source of truth).
    public static let transcript = Self(rawValue: "transcript")
    /// The native agent transcript (`claude --resume` history) — best-effort memory carry.
    public static let nativeTranscript = Self(rawValue: "nativeTranscript")
    /// An opaque, backend-versioned payload identified by `TransferChunk.itemID`.
    public static let backendPayload = Self(rawValue: "backendPayload")

    public static let allCases: [Self] = [.bundle, .transcript, .nativeTranscript, .backendPayload]

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Why a session can't be transferred, shared by the source-side classifier (which shows the
/// reason and never offers) and the destination-side wire reject. Raw-string-backed so an
/// older peer decodes a newer reason as its raw value instead of throwing.
public struct TransferRejectReason: RawRepresentable, Sendable, Codable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    // Source-side (the session/repo can't be packaged):
    /// Status has a live backend process (running / provisioning / mid-approval) — quiesce first.
    public static let notQuiescent = TransferRejectReason(rawValue: "notQuiescent")
    /// An nvrsion (shared-trunk) session — no per-session worktree/branch to bundle.
    public static let nvrsion = TransferRejectReason(rawValue: "nvrsion")
    /// A nested session, or a parent of still-live children — its lineage can't move alone.
    public static let nestedOrParent = TransferRejectReason(rawValue: "nestedOrParent")
    /// The repo is a shallow clone — its history can't be bundled prerequisite-free.
    public static let shallowRepo = TransferRejectReason(rawValue: "shallowRepo")
    /// The repo is a partial (filtered/promisor) clone.
    public static let partialClone = TransferRejectReason(rawValue: "partialClone")
    /// The repo uses Git LFS — pointer files would move without their objects.
    public static let lfsRepo = TransferRejectReason(rawValue: "lfsRepo")
    /// The repo has submodules — their checkouts don't ride the bundle.
    public static let submoduleRepo = TransferRejectReason(rawValue: "submoduleRepo")
    /// The session has no worktree/branch to move.
    public static let noWorktree = TransferRejectReason(rawValue: "noWorktree")

    // Destination-side (the offer can't be accepted):
    /// No matching project on the destination — the user must add it there first.
    public static let projectNotFound = TransferRejectReason(rawValue: "projectNotFound")
    /// The destination already has a branch by that name.
    public static let branchCollision = TransferRejectReason(rawValue: "branchCollision")
    /// The transcript header version exceeds what the destination supports.
    public static let versionMismatch = TransferRejectReason(rawValue: "versionMismatch")
    /// The destination doesn't support this transfer format version.
    public static let unsupportedFormat = TransferRejectReason(rawValue: "unsupportedFormat")
    /// Transfer support is unavailable for the destination's current runtime profile.
    public static let transferUnavailable = TransferRejectReason(rawValue: "transferUnavailable")
    /// A transfer for this session is already in progress on the destination.
    public static let alreadyTransferring = TransferRejectReason(rawValue: "alreadyTransferring")
    /// A hash check failed or a git operation errored during staging.
    public static let verificationFailed = TransferRejectReason(rawValue: "verificationFailed")
    /// The destination hit an unexpected internal error.
    public static let internalError = TransferRejectReason(rawValue: "internalError")
    /// The destination's own presence card says `departing` (AGENT_EVACUATION R8): it is leaving
    /// the mesh and will not take new sessions. Not source-side, so a sweep tries another refuge.
    public static let departing = TransferRejectReason(rawValue: "departing")

    public static let unsupportedFormatSourceMessage =
        "Update Nucleic on the destination Mac, then try the transfer again."

    /// User-facing text.
    public var message: String {
        switch self {
        case .notQuiescent: "The agent is still working — wait for the turn to finish or interrupt it."
        case .nvrsion: "Shared-trunk (nvrsion) sessions can't be moved yet."
        case .nestedOrParent: "This session is part of a stack of dependent sessions and can't move on its own."
        case .shallowRepo: "This project is a shallow clone, which can't be moved."
        case .partialClone: "This project is a partial clone, which can't be moved."
        case .lfsRepo: "This project uses Git LFS, which isn't supported for transfer yet."
        case .submoduleRepo: "This project has submodules, which aren't supported for transfer yet."
        case .noWorktree: "This session has no worktree to move."
        case .projectNotFound: "The other Mac doesn't have this project. Add it there, then try again."
        case .branchCollision: "The other Mac already has a branch with this session's name."
        case .versionMismatch: "The other Mac is running an older version that can't read this session."
        case .unsupportedFormat: "The other Mac doesn't support session transfer at this version."
        case .alreadyTransferring: "This session is already being transferred."
        case .verificationFailed: "The transfer data failed verification."
        case .internalError: "The other Mac hit an error importing the session."
        case .departing: "The other Mac is shutting down and isn't taking new sessions."
        default: "This session can't be transferred (\(rawValue))."
        }
    }
}

/// One backend-owned payload advertised outside `TransferOffer.knownItems`, so a v1 peer can
/// decode the complete v2 offer before rejecting its format version.
public struct TransferBackendPayloadDescriptor: Sendable, Codable, Equatable {
    public let itemID: String
    public let backendID: BackendID
    public let payloadVersion: Int
    public let metadata: Data
    public let restoresBackendSession: Bool
    public let byteCount: Int
    public let sha256: String
    public let chunkCount: Int

    public init(
        itemID: String, backendID: BackendID, payloadVersion: Int, metadata: Data,
        restoresBackendSession: Bool, byteCount: Int, sha256: String, chunkCount: Int
    ) {
        self.itemID = itemID
        self.backendID = backendID
        self.payloadVersion = payloadVersion
        self.metadata = metadata
        self.restoresBackendSession = restoresBackendSession
        self.byteCount = byteCount
        self.sha256 = sha256
        self.chunkCount = chunkCount
    }

    private enum CodingKeys: String, CodingKey {
        case itemID, backendID, payloadVersion, metadata, restoresBackendSession
        case byteCount, sha256, chunkCount
    }
}

/// Resume cursor for one opaque backend payload. `nextChunkIndex == chunkCount` means the
/// destination already holds and verified the complete payload.
public struct TransferBackendPayloadResume: Sendable, Codable, Equatable {
    public let itemID: String
    public let nextChunkIndex: Int

    public init(itemID: String, nextChunkIndex: Int) {
        self.itemID = itemID
        self.nextChunkIndex = nextChunkIndex
    }

    private enum CodingKeys: String, CodingKey {
        case itemID, nextChunkIndex
    }
}

/// A portable projection of the source's session row. Paths (worktree / transcript / native)
/// are deliberately **absent** — the destination recomputes them under its own layout. Status
/// is normalized to a quiescent state at the destination, so it isn't carried.
public struct SessionTransferRecord: Sendable, Codable, Equatable {
    public let sessionID: SessionID
    public let backend: BackendID
    /// The native agent session id, for `--resume` memory carry. Nil ⇒ fresh context.
    public let backendSessionID: String?
    public let title: String
    public let branch: String
    /// The fork-point commit — the natural bundle base and the destination's `haveSHA` candidate.
    public let baseSHA: String
    public let model: String?
    public let effort: String?
    public let lastSeq: UInt64
    public let createdAt: Date
    /// Hydrangea: the device this session was originally dispatched from, when
    /// Hydrangea-managed. Rides the transfer so the NEW owner keeps rebalancing the session between
    /// turns (and keeps excluding the origin device). Nil for an ordinary session — and when
    /// decoding an older peer's offer.
    public let hydrangeaOriginDeviceID: String?
    /// The source's session-fence generation (AGENT_RESUSCITATION §4.3). The destination
    /// activates one generation higher, so a moved session always outranks every stamp the source
    /// ever published. Nil from a pre-fence peer.
    public let ownerGeneration: UInt64?
    /// Whether the chat runs in the provider's fast mode, so a move does not silently drop it. Nil at
    /// standard speed and from an older peer.
    public let fastMode: Bool?

    public init(
        sessionID: SessionID, backend: BackendID, backendSessionID: String?,
        title: String, branch: String, baseSHA: String,
        model: String?, effort: String?, lastSeq: UInt64, createdAt: Date,
        hydrangeaOriginDeviceID: String? = nil, ownerGeneration: UInt64? = nil,
        fastMode: Bool? = nil
    ) {
        self.sessionID = sessionID
        self.backend = backend
        self.backendSessionID = backendSessionID
        self.title = title
        self.branch = branch
        self.baseSHA = baseSHA
        self.model = model
        self.effort = effort
        self.lastSeq = lastSeq
        self.createdAt = createdAt
        self.hydrangeaOriginDeviceID = hydrangeaOriginDeviceID
        self.ownerGeneration = ownerGeneration
        self.fastMode = fastMode
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, backend, backendSessionID, title, branch, baseSHA
        case model, effort, lastSeq, createdAt, ownerGeneration, fastMode
        // Pinned to its pre-Hydrangea spelling — the wire key predates the rename.
        case hydrangeaOriginDeviceID = "covalenceOriginDeviceID"
        // Older wire key still emitted by peers from two renames ago. Decoded as a fallback and
        // dual-emitted during the transition so a mixed-version mesh interops.
        case legacyHydrangeaOriginDeviceID = "carbonOriginDeviceID"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        backend = try c.decode(BackendID.self, forKey: .backend)
        backendSessionID = try c.decodeIfPresent(String.self, forKey: .backendSessionID)
        title = try c.decode(String.self, forKey: .title)
        branch = try c.decode(String.self, forKey: .branch)
        baseSHA = try c.decode(String.self, forKey: .baseSHA)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        lastSeq = try c.decode(UInt64.self, forKey: .lastSeq)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        // Additive (Hydrangea) — absent from an older peer's record. Fall back to the pre-rename
        // "carbonOriginDeviceID" key so a session dispatched by a not-yet-updated peer still lands.
        hydrangeaOriginDeviceID = try c.decodeIfPresent(String.self, forKey: .hydrangeaOriginDeviceID)
            ?? c.decodeIfPresent(String.self, forKey: .legacyHydrangeaOriginDeviceID)
        ownerGeneration = try c.decodeIfPresent(UInt64.self, forKey: .ownerGeneration)
        fastMode = try c.decodeIfPresent(Bool.self, forKey: .fastMode)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(backend, forKey: .backend)
        try c.encodeIfPresent(backendSessionID, forKey: .backendSessionID)
        try c.encode(title, forKey: .title)
        try c.encode(branch, forKey: .branch)
        try c.encode(baseSHA, forKey: .baseSHA)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(effort, forKey: .effort)
        try c.encode(lastSeq, forKey: .lastSeq)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(hydrangeaOriginDeviceID, forKey: .hydrangeaOriginDeviceID)
        // Dual-emit the legacy key so pre-rename peers still read the origin marker.
        try c.encodeIfPresent(hydrangeaOriginDeviceID, forKey: .legacyHydrangeaOriginDeviceID)
        try c.encodeIfPresent(ownerGeneration, forKey: .ownerGeneration)
        try c.encodeIfPresent(fastMode, forKey: .fastMode)
    }
}

/// How the destination matches an incoming session to one of its local projects: project UUID
/// first, then repo identity (root-commit SHA / normalized remote), so a project the user added
/// separately on each Mac — hence under different UUIDs — still matches.
public struct ProjectDescriptor: Sendable, Codable, Equatable {
    public let projectID: ProjectID
    public let name: String
    /// SHA of the repo's first (parentless) commit — a stable repo fingerprint.
    public let rootCommitSHA: String?
    /// `origin` remote, normalized (scheme/creds/`.git`/trailing-slash stripped) for comparison.
    public let normalizedRemote: String?
    public let defaultBranch: String
    /// A usable origin URL with password, token, URL user-info, query, and fragment removed.
    public let cloneURL: String?

    public init(
        projectID: ProjectID, name: String, rootCommitSHA: String?,
        normalizedRemote: String?, defaultBranch: String, cloneURL: String? = nil
    ) {
        self.projectID = projectID
        self.name = name
        self.rootCommitSHA = rootCommitSHA
        self.normalizedRemote = normalizedRemote
        self.defaultBranch = defaultBranch
        self.cloneURL = cloneURL
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, name, rootCommitSHA, normalizedRemote, defaultBranch, cloneURL
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try c.decode(ProjectID.self, forKey: .projectID)
        name = try c.decode(String.self, forKey: .name)
        rootCommitSHA = try c.decodeIfPresent(String.self, forKey: .rootCommitSHA)
        normalizedRemote = try c.decodeIfPresent(String.self, forKey: .normalizedRemote)
        defaultBranch = try c.decode(String.self, forKey: .defaultBranch)
        cloneURL = try c.decodeIfPresent(String.self, forKey: .cloneURL)
    }

    /// Writes the five legacy keys exactly as the synthesized encoder did — required values, and
    /// `encodeIfPresent` for the two legacy optionals — so a descriptor without a clone URL is
    /// byte-identical to its pre-slice-3 encoding.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(rootCommitSHA, forKey: .rootCommitSHA)
        try c.encodeIfPresent(normalizedRemote, forKey: .normalizedRemote)
        try c.encode(defaultBranch, forKey: .defaultBranch)
        try c.encodeIfPresent(cloneURL, forKey: .cloneURL)
    }

    /// Whether `other` (a local project descriptor) is the same repo as this one — same UUID,
    /// or same root commit, or same normalized remote.
    ///
    /// Legacy transfer and pinless compatibility dispatch only: materialization identity authority
    /// is `materializationIdentityMatch(_:)`, which can also say "conflict".
    public func matches(_ other: ProjectDescriptor) -> Bool {
        if projectID == other.projectID { return true }
        if let a = rootCommitSHA, let b = other.rootCommitSHA, a == b { return true }
        if let a = normalizedRemote, let b = other.normalizedRemote, !a.isEmpty, a == b { return true }
        return false
    }
}

/// The three answers a materialization destination needs from an identity comparison. Unlike the
/// legacy OR-rule, a positive fact cannot outvote a contradicting one: disagreement is `conflict`,
/// which is never adoptable.
public enum HydrangeaMaterializationIdentityMatch: Sendable, Equatable {
    case match
    case noMatch
    case conflict
}

extension ProjectDescriptor {
    /// Return the credential-free network clone URL which may be published to another device.
    /// Local transports and paths deliberately remain valid for explicit local callers of
    /// ``validatedCloneURL(_:)``, but never cross this publication boundary.
    ///
    /// h3-sdk-fix-7 (item 6): a `<scheme>://` URL must first pass `HydrangeaRemoteURLBytes.schemeURL` (the normalised
    /// remote's byte rule, which does not depend on how Foundation parses the URL): a password holding `/`, `?` or `#`,
    /// or an `@` in the path, publishes nothing. What is published for a URL that passes is unchanged (user, password,
    /// query and fragment cleared).
    ///
    /// "Credential-free" means the URL's userinfo is never published. Two shapes cannot be told from a URL that holds
    /// no credential, so they ARE published as they are (h3-sdk-fix-9, the stated residual): a token placed in the
    /// URL's path (`https://forge.example/<token>/repo`), which reads as a path; and a password in a URL that has no
    /// `@` (`https://user:12345/o/r`), which reads as host `user` and port `12345`. A caller must not keep a secret in
    /// either place and rely on this function to drop it.
    public static func publishableCloneURL(_ raw: String) -> String? {
        guard raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, publicationCloneURLHasValidEscapes(value),
              value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { return nil }

        if value.range(of: "://") != nil {
            guard case .parts = HydrangeaRemoteURLBytes.schemeURL(Array(value.utf8)) else { return nil }
            guard var components = URLComponents(string: value),
                  let scheme = components.scheme?.lowercased(),
                  ["https", "ssh", "git"].contains(scheme),
                  let host = components.host, !host.isEmpty,
                  publicationCloneURLHostIsValid(host),
                  !components.percentEncodedPath.isEmpty,
                  components.percentEncodedPath != "/"
            else { return nil }
            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil
            guard let sanitized = components.string,
                  validatedCloneURL(sanitized) != nil
            else { return nil }
            return sanitized
        }

        // Git's scp form is `[user@]host:path`. Query/fragment spellings are credential surfaces
        // at publication time even though scp paths can technically contain those characters.
        let end = value.firstIndex(where: { $0 == "?" || $0 == "#" }) ?? value.endIndex
        let body = String(value[..<end])
        let firstAt = body.firstIndex(of: "@")
        let colon = firstAt.flatMap { body[..<$0].lastIndex(of: ":") }
            ?? firstAt.flatMap { body[$0...].firstIndex(of: ":") }
            ?? body.firstIndex(of: ":")
        guard let colon, colon != body.startIndex else { return nil }
        let authority = body[..<colon]
        let path = body[body.index(after: colon)...]
        guard !path.isEmpty, !path.hasPrefix("~"), !path.contains("@"),
              !path.contains("\\"), !authority.contains("/"), !authority.contains("\\")
        else { return nil }
        let pieces = authority.split(separator: "@", omittingEmptySubsequences: false)
        guard pieces.count <= 2, pieces.allSatisfy({ !$0.isEmpty }),
              let host = pieces.last, publicationCloneURLHostIsValid(String(host))
        else { return nil }
        if pieces.count == 1, host.utf8.count == 1,
            let byte = host.utf8.first,
            (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        {
            return nil
        }
        let sanitized = String(host) + ":" + path
        return validatedCloneURL(sanitized)
    }
}

public extension ProjectDescriptor {
    /// Accept only Git transports which do not delegate URL handling to an arbitrary helper.
    ///
    /// Git's `ext::` remote helper syntax is command execution, and an argument beginning with
    /// `-` can be parsed as an option at a poorly fenced call site. Keep the rule in protocol so
    /// publishers and every receiving implementation make the same decision before a value gets
    /// anywhere near `git clone` or `git remote add`.
    ///
    /// The `ext::` test is deliberately a *prefix* test, because that is the only position in which
    /// Git reads a remote helper: it scans URL-scheme characters from the start and takes the name
    /// before a `::` it reaches that way, so `ext::` anywhere else is ordinary path text. That does
    /// leave the general `<helper>::<address>` spelling — `anything::x` survives here as scp form
    /// (authority `anything`, path `:x`) and would run `git-remote-anything`. What closes it is the
    /// execution boundary: `receiverCloneURL` restores the `git@` publication stripped, and `@` is
    /// not a scheme character, so Git's scan stops before the `::` and the value is read as scp
    /// form. Every caller that hands a peer-supplied URL to `git` therefore goes through
    /// `receiverCloneURL`, not this function directly.
    static func validatedCloneURL(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.hasPrefix("-"),
              !value.lowercased().hasPrefix("ext::"),
              value.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { return nil }

        if let separator = value.range(of: "://") {
            let scheme = value[..<separator.lowerBound].lowercased()
            guard ["https", "ssh", "git", "file"].contains(scheme),
                  let components = URLComponents(string: value),
                  components.scheme?.lowercased() == scheme
            else { return nil }
            if scheme == "file" {
                guard components.host?.isEmpty == false || !components.path.isEmpty else {
                    return nil
                }
            } else {
                guard components.host?.isEmpty == false else { return nil }
            }
            return value
        }

        // Git's scp form is `[user@]host:path`. A bare path is intentionally not publishable:
        // cross-device materialization cannot give it a stable meaning, while `file://` is
        // explicit and remains available for callers that deliberately need a local transport.
        guard cloneURLScpParts(value) != nil else { return nil }
        return value
    }

    /// Restore Git's conventional SSH user at the execution boundary after publication removed it.
    public static func receiverCloneURL(_ raw: String) -> String? {
        guard let value = validatedCloneURL(raw) else { return nil }
        if value.range(of: "://") != nil { return value }
        guard let scp = cloneURLScpParts(value) else { return nil }
        return scp.hasExplicitUser ? value : "git@\(value)"
    }

    /// Strict identity for materialization: the pinned scorer and the receiving AppStore both route
    /// from this one function so they cannot drift.
    ///
    /// Two identity facts are compared — root commit SHA and normalized remote — and only when both
    /// sides state them. Same project ID plus any present/present disagreement is `.conflict`;
    /// same ID with nothing disagreeing is `.match`. For different IDs at least one present fact
    /// must agree and none may disagree; one agreeing fact paired with a disagreeing other is
    /// `.conflict`, and no agreeing fact at all is `.noMatch` — however many facts disagree.
    ///
    /// That last rule is what keeps an unrelated repository out of the answer. Two different repos
    /// disagree on *every* fact they both state, and until 2026-10-02 that read as `.conflict`: any
    /// host holding even one other project was barred from the materializer tier for every
    /// dispatch, and its receiver refused every materialization.
    func materializationIdentityMatch(
        _ other: ProjectDescriptor
    ) -> HydrangeaMaterializationIdentityMatch {
        // A stated-but-empty remote is no statement at all, matching `matches`'s treatment.
        func present(_ value: String?) -> String? {
            guard let value, !value.isEmpty else { return nil }
            return value
        }

        var agreed = false
        var disagreed = false
        for (a, b) in [
            (present(rootCommitSHA), present(other.rootCommitSHA)),
            (present(normalizedRemote), present(other.normalizedRemote)),
        ] {
            guard let a, let b else { continue }
            if a == b { agreed = true } else { disagreed = true }
        }

        if projectID == other.projectID { return disagreed ? .conflict : .match }
        // Different IDs: a contradiction only means something next to a fact that says these are
        // the same repository. Without one, the two are simply different projects.
        guard agreed else { return .noMatch }
        return disagreed ? .conflict : .match
    }
}

private func cloneURLScpParts(_ value: String) -> (hasExplicitUser: Bool, host: Substring, path: Substring)? {
    guard let colon = value.firstIndex(of: ":"), colon != value.startIndex else { return nil }
    let authority = value[..<colon]
    let path = value[value.index(after: colon)...]
    guard !authority.isEmpty, !path.isEmpty,
          !authority.contains("/"), !authority.contains("\\"),
          !path.hasPrefix("//")
    else { return nil }
    let pieces = authority.split(separator: "@", omittingEmptySubsequences: false)
    guard pieces.count <= 2, pieces.allSatisfy({ !$0.isEmpty }), let host = pieces.last else {
        return nil
    }
    return (pieces.count == 2, host, path)
}

private func publicationCloneURLHasValidEscapes(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    var index = 0
    while index < bytes.count {
        if bytes[index] == 0x25 {
            guard index + 2 < bytes.count,
                  publicationCloneURLIsHex(bytes[index + 1]),
                  publicationCloneURLIsHex(bytes[index + 2])
            else { return false }
            index += 3
        } else {
            index += 1
        }
    }
    return true
}

private func publicationCloneURLIsHex(_ byte: UInt8) -> Bool {
    (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte)
        || (0x61...0x66).contains(byte)
}

private func publicationCloneURLHostIsValid(_ host: String) -> Bool {
    guard !host.isEmpty, host != ".", host != "..",
          host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
          !host.contains("/"), !host.contains("\\"), !host.contains("@"),
          !publicationCloneURLHostIsReserved(host)
    else { return false }
    return true
}

private func publicationCloneURLHostIsReserved(_ host: String) -> Bool {
    let unbracketed: Substring
    if host.hasPrefix("["), host.hasSuffix("]") {
        unbracketed = host.dropFirst().dropLast()
    } else {
        unbracketed = host[...]
    }
    var normalized = unbracketed.lowercased()
    while normalized.hasSuffix(".") { normalized.removeLast() }
    if normalized == "localhost" || normalized.hasSuffix(".localhost") {
        return true
    }
    let bytes = normalized.utf8
    if !bytes.isEmpty, bytes.allSatisfy({ (0x30...0x39).contains($0) }) {
        return true
    }

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    var ipv6 = in6_addr()
    let parsesAsIPv6 = normalized.withCString { address in
        inet_pton(AF_INET6, address, &ipv6) == 1
    }
    if parsesAsIPv6 {
        let ipv6Bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        let isUnspecified = ipv6Bytes.allSatisfy { $0 == 0 }
        let isLoopback = ipv6Bytes.dropLast().allSatisfy { $0 == 0 } && ipv6Bytes.last == 1
        let isMappedLoopback = ipv6Bytes.count == 16
            && ipv6Bytes.prefix(10).allSatisfy { $0 == 0 }
            && ipv6Bytes[10] == 0xff && ipv6Bytes[11] == 0xff
            && ipv6Bytes[12] == 127
        if isUnspecified || isLoopback || isMappedLoopback {
            return true
        }
    }
#endif

    if let ipv4Bytes = publicationCloneURLIPv4Bytes(normalized),
       ipv4Bytes[0] == 127 || ipv4Bytes.allSatisfy({ $0 == 0 })
    {
        return true
    }

    return false
}

private func publicationCloneURLIPv4Bytes(_ normalized: String) -> [UInt8]? {
    let legacyBytes = publicationCloneURLLegacyIPv4Bytes(normalized)
#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
    var address = in_addr()
    let parsesAsDottedIPv4 = normalized.withCString { value in
        inet_pton(AF_INET, value, &address) == 1
    }
    if parsesAsDottedIPv4 {
        if let legacyBytes { return legacyBytes }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        if bytes.count == 4 { return bytes }
    }
    let parsesAsLegacyIPv4 = normalized.withCString { value in
        inet_aton(value, &address) == 1
    }
    if parsesAsLegacyIPv4 {
        if let legacyBytes { return legacyBytes }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        if bytes.count == 4 { return bytes }
    }
#endif
    return legacyBytes
}

private func publicationCloneURLLegacyIPv4Bytes(_ normalized: String) -> [UInt8]? {
    let components = normalized.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...4).contains(components.count) else { return nil }
    var parts: [UInt64] = []
    for component in components {
        guard let part = publicationCloneURLLegacyIPv4Number(component) else { return nil }
        parts.append(part)
    }

    let value: UInt64
    switch parts.count {
    case 1:
        guard parts[0] <= 0xffff_ffff else { return nil }
        value = parts[0]
    case 2:
        guard parts[0] <= 0xff, parts[1] <= 0xff_ffff else { return nil }
        value = (parts[0] << 24) | parts[1]
    case 3:
        guard parts[0] <= 0xff, parts[1] <= 0xff, parts[2] <= 0xffff else { return nil }
        value = (parts[0] << 24) | (parts[1] << 16) | parts[2]
    case 4:
        guard parts.allSatisfy({ $0 <= 0xff }) else { return nil }
        value = (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    default:
        return nil
    }
    return [
        UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
        UInt8((value >> 8) & 0xff), UInt8(value & 0xff),
    ]
}

private func publicationCloneURLLegacyIPv4Number(_ component: Substring) -> UInt64? {
    let bytes = Array(component.utf8)
    guard !bytes.isEmpty else { return nil }
    let radix: UInt64
    let start: Int
    if bytes.count >= 2, bytes[0] == 0x30,
       bytes[1] == 0x78 || bytes[1] == 0x58
    {
        radix = 16
        start = 2
    } else if bytes.count > 1, bytes[0] == 0x30 {
        radix = 8
        start = 1
    } else {
        radix = 10
        start = 0
    }
    guard start < bytes.count else { return nil }

    var value: UInt64 = 0
    for byte in bytes[start...] {
        let digit: UInt64
        switch byte {
        case 0x30...0x39:
            digit = UInt64(byte - 0x30)
        case 0x41...0x46:
            digit = UInt64(byte - 0x41 + 10)
        case 0x61...0x66:
            digit = UInt64(byte - 0x61 + 10)
        default:
            return nil
        }
        guard digit < radix else { return nil }
        let (scaled, scaleOverflow) = value.multipliedReportingOverflow(by: radix)
        let (next, addOverflow) = scaled.addingReportingOverflow(digit)
        guard !scaleOverflow, !addOverflow else { return nil }
        value = next
    }
    return value
}

/// One item's whole-content descriptor. For `transcript`/`nativeTranscript` this is known at
/// offer time; the `bundle`'s descriptor is finalized after the destination reports its
/// `haveSHAs`, so it arrives with the chunk stream (each chunk repeats it) rather than in the offer.
public struct TransferItemDescriptor: Sendable, Codable, Equatable {
    public let kind: TransferItemKind
    public let byteCount: Int
    public let sha256: String
    public let chunkCount: Int

    public init(kind: TransferItemKind, byteCount: Int, sha256: String, chunkCount: Int) {
        self.kind = kind
        self.byteCount = byteCount
        self.sha256 = sha256
        self.chunkCount = chunkCount
    }
}

/// Source→dest: the opening manifest. Carries everything the destination needs to accept or
/// reject *before* any bytes move — the session projection, project identity, transcript
/// version, the base SHAs the source could bundle against, and the descriptors for the items
/// known up front (the git bundle's descriptor rides its chunks instead).
public struct TransferOffer: Sendable, Codable, Equatable {
    public let transferID: String
    public let formatVersion: Int
    public let record: SessionTransferRecord
    public let project: ProjectDescriptor
    /// `SessionHeader.version` of the transcript being sent, checked against the dest's max.
    public let transcriptHeaderVersion: Int
    /// SHAs the source can bundle against (baseSHA, and the branch tip) — the dest picks which
    /// it already has to keep the bundle prerequisite-based; none in common ⇒ full-history bundle.
    public let availableBaseSHAs: [String]
    /// Descriptors known at offer time (transcript, optional native transcript). The bundle's is
    /// finalized post-accept and travels with its chunks.
    public let knownItems: [TransferItemDescriptor]
    /// Opaque v2 payload descriptors. Kept outside `knownItems` so a v1 enum decoder never sees
    /// `.backendPayload` while eagerly decoding an offer it will reject at the format gate.
    public let backendPayloadItems: [TransferBackendPayloadDescriptor]
    /// Additive: present when the move is part of an evacuation (R7). Encoded only when non-nil; a
    /// malformed value drops only this field, and an older destination ignores it.
    public let evacuation: HydrangeaEvacuationContext?
    /// Additive: where the agent run paused at a durable step boundary, so the destination can
    /// continue the same turn (platform plan B2). Encoded only when non-nil; a malformed value
    /// drops only this field and the destination does a quiescent import.
    public let stepCheckpoint: AgentStepCheckpoint?
    /// Additive (C3 N6): the session's trace head, sealed inside the source lease. The destination
    /// continues the trace chain from it and fetches the parent lazily. Encoded only when non-nil;
    /// a malformed value drops only this field, and an older (or trace-less) destination starts a
    /// new chain that opens with `gap(ownerChange)`.
    public let traceHead: HydrangeaHead?

    public init(
        transferID: String, formatVersion: Int = SessionTransferFormat.version,
        record: SessionTransferRecord, project: ProjectDescriptor,
        transcriptHeaderVersion: Int, availableBaseSHAs: [String],
        knownItems: [TransferItemDescriptor],
        backendPayloadItems: [TransferBackendPayloadDescriptor] = [],
        evacuation: HydrangeaEvacuationContext? = nil,
        stepCheckpoint: AgentStepCheckpoint? = nil,
        traceHead: HydrangeaHead? = nil
    ) {
        self.transferID = transferID
        self.formatVersion = formatVersion
        self.record = record
        self.project = project
        self.transcriptHeaderVersion = transcriptHeaderVersion
        self.availableBaseSHAs = availableBaseSHAs
        self.knownItems = knownItems
        self.backendPayloadItems = backendPayloadItems
        self.evacuation = evacuation
        self.stepCheckpoint = stepCheckpoint
        self.traceHead = traceHead
    }

    private enum CodingKeys: String, CodingKey {
        case transferID, formatVersion, record, project, transcriptHeaderVersion
        case availableBaseSHAs, knownItems, backendPayloadItems, evacuation, stepCheckpoint
        case traceHead
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transferID = try c.decode(String.self, forKey: .transferID)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        record = try c.decode(SessionTransferRecord.self, forKey: .record)
        project = try c.decode(ProjectDescriptor.self, forKey: .project)
        transcriptHeaderVersion = try c.decode(Int.self, forKey: .transcriptHeaderVersion)
        availableBaseSHAs = try c.decode([String].self, forKey: .availableBaseSHAs)
        knownItems = try c.decode([TransferItemDescriptor].self, forKey: .knownItems)
        backendPayloadItems =
            try c.decodeIfPresent([TransferBackendPayloadDescriptor].self, forKey: .backendPayloadItems) ?? []
        evacuation = (try? c.decodeIfPresent(HydrangeaEvacuationContext.self, forKey: .evacuation)) ?? nil
        stepCheckpoint = (try? c.decodeIfPresent(AgentStepCheckpoint.self, forKey: .stepCheckpoint)) ?? nil
        traceHead = (try? c.decodeIfPresent(HydrangeaHead.self, forKey: .traceHead)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(transferID, forKey: .transferID)
        try c.encode(formatVersion, forKey: .formatVersion)
        try c.encode(record, forKey: .record)
        try c.encode(project, forKey: .project)
        try c.encode(transcriptHeaderVersion, forKey: .transcriptHeaderVersion)
        try c.encode(availableBaseSHAs, forKey: .availableBaseSHAs)
        try c.encode(knownItems, forKey: .knownItems)
        if !backendPayloadItems.isEmpty {
            try c.encode(backendPayloadItems, forKey: .backendPayloadItems)
        }
        try c.encodeIfPresent(evacuation, forKey: .evacuation)
        try c.encodeIfPresent(stepCheckpoint, forKey: .stepCheckpoint)
        try c.encodeIfPresent(traceHead, forKey: .traceHead)
    }
}

/// Dest→source: the offer is accepted. Names the destination's local project id (the source
/// remaps `record.projectID` to it), the SHAs the destination already has (so the source
/// bundles `^have`), and — for resume — the chunk index to resume each partially-staged item from.
public struct TransferAccept: Sendable, Codable, Equatable {
    public let transferID: String
    public let resolvedProjectID: ProjectID
    public let haveSHAs: [String]
    /// Per-item resume cursor: the next chunk index the destination still needs. Absent/empty ⇒
    /// start every item from chunk 0.
    public let resumeFrom: [TransferItemKind: Int]
    /// Items the destination already holds whole and the source should NOT stream — the
    /// transcript analogue of `haveSHAs`. Today this is the `.transcript` a destination adopted
    /// from its mesh transcript mirror (full-transcript sync keeps active sessions mirrored on
    /// every Mac, so a between-turn Hydrangea move usually only streams the git bundle). Additive:
    /// an older destination never claims one; an older source ignores the field and streams
    /// everything (the destination's chunk path tolerates the redundant item).
    public let alreadyHaveItems: [TransferItemKind]
    /// Per-item cursors for opaque payloads, separate from the frozen legacy dictionary shape.
    public let backendPayloadResume: [TransferBackendPayloadResume]
    /// Opaque items the destination deliberately will not host.
    public let skippedBackendPayloadItemIDs: [String]

    public init(
        transferID: String, resolvedProjectID: ProjectID,
        haveSHAs: [String], resumeFrom: [TransferItemKind: Int] = [:],
        alreadyHaveItems: [TransferItemKind] = [],
        backendPayloadResume: [TransferBackendPayloadResume] = [],
        skippedBackendPayloadItemIDs: [String] = []
    ) {
        self.transferID = transferID
        self.resolvedProjectID = resolvedProjectID
        self.haveSHAs = haveSHAs
        self.resumeFrom = resumeFrom
        self.alreadyHaveItems = alreadyHaveItems
        self.backendPayloadResume = backendPayloadResume.sorted { $0.itemID < $1.itemID }
        self.skippedBackendPayloadItemIDs = skippedBackendPayloadItemIDs
    }

    private enum CodingKeys: String, CodingKey {
        case transferID, resolvedProjectID, haveSHAs, resumeFrom, alreadyHaveItems
        case backendPayloadResume, skippedBackendPayloadItemIDs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transferID = try c.decode(String.self, forKey: .transferID)
        resolvedProjectID = try c.decode(ProjectID.self, forKey: .resolvedProjectID)
        haveSHAs = try c.decode([String].self, forKey: .haveSHAs)
        resumeFrom = try c.decodeIfPresent([TransferItemKind: Int].self, forKey: .resumeFrom) ?? [:]
        // Additive (mirror adoption) — absent from an older destination's accept.
        alreadyHaveItems =
            try c.decodeIfPresent([TransferItemKind].self, forKey: .alreadyHaveItems) ?? []
        backendPayloadResume = try c.decodeIfPresent(
            [TransferBackendPayloadResume].self, forKey: .backendPayloadResume)?.sorted {
                $0.itemID < $1.itemID
            } ?? []
        skippedBackendPayloadItemIDs =
            try c.decodeIfPresent([String].self, forKey: .skippedBackendPayloadItemIDs) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(transferID, forKey: .transferID)
        try c.encode(resolvedProjectID, forKey: .resolvedProjectID)
        try c.encode(haveSHAs, forKey: .haveSHAs)
        try c.encode(resumeFrom, forKey: .resumeFrom)
        try c.encode(alreadyHaveItems, forKey: .alreadyHaveItems)
        if !backendPayloadResume.isEmpty {
            try c.encode(backendPayloadResume, forKey: .backendPayloadResume)
        }
        if !skippedBackendPayloadItemIDs.isEmpty {
            try c.encode(skippedBackendPayloadItemIDs, forKey: .skippedBackendPayloadItemIDs)
        }
    }
}

/// Dest→source: the offer is rejected with a typed reason (at offer time, or later if staging
/// fails). Terminal for this transfer.
public struct TransferReject: Sendable, Codable, Equatable {
    public let transferID: String
    public let reason: TransferRejectReason
    public let message: String

    public init(transferID: String, reason: TransferRejectReason, message: String? = nil) {
        self.transferID = transferID
        self.reason = reason
        self.message = message ?? reason.message
    }
}

/// Source→dest: one ordered slice of an item. Each chunk repeats the item's whole `sha256` and
/// `chunkCount` so the destination can verify the reassembled item and tolerate resume without a
/// separate per-item manifest. `data` is raw bytes, ≤ `TransferChunk.maxDataBytes`.
public struct TransferChunk: Sendable, Codable, Equatable {
    /// Max raw payload per chunk (2 MiB) — below the 16 MiB frame cap with headroom.
    public static let maxDataBytes = 2 * 1024 * 1024

    public let transferID: String
    public let kind: TransferItemKind
    public let chunkIndex: Int
    public let chunkCount: Int
    public let sha256: String
    public let data: Data
    /// Required for `.backendPayload`; omitted for every legacy item kind.
    public let itemID: String?

    public init(
        transferID: String, kind: TransferItemKind, chunkIndex: Int,
        chunkCount: Int, sha256: String, data: Data, itemID: String? = nil
    ) {
        self.transferID = transferID
        self.kind = kind
        self.chunkIndex = chunkIndex
        self.chunkCount = chunkCount
        self.sha256 = sha256
        self.data = data
        self.itemID = itemID
    }

    private enum CodingKeys: String, CodingKey {
        case transferID, kind, chunkIndex, chunkCount, sha256, data, itemID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transferID = try c.decode(String.self, forKey: .transferID)
        kind = try c.decode(TransferItemKind.self, forKey: .kind)
        chunkIndex = try c.decode(Int.self, forKey: .chunkIndex)
        chunkCount = try c.decode(Int.self, forKey: .chunkCount)
        sha256 = try c.decode(String.self, forKey: .sha256)
        data = try c.decode(Data.self, forKey: .data)
        itemID = try c.decodeIfPresent(String.self, forKey: .itemID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(transferID, forKey: .transferID)
        try c.encode(kind, forKey: .kind)
        try c.encode(chunkIndex, forKey: .chunkIndex)
        try c.encode(chunkCount, forKey: .chunkCount)
        try c.encode(sha256, forKey: .sha256)
        try c.encode(data, forKey: .data)
        try c.encodeIfPresent(itemID, forKey: .itemID)
    }
}

/// Dest→source: a chunk landed and was persisted — the stop-and-wait flow-control ack the
/// source's send window slides on.
public struct TransferChunkAck: Sendable, Codable, Equatable {
    public let transferID: String
    public let kind: TransferItemKind
    public let chunkIndex: Int
    /// Echoes the opaque descriptor ID; omitted for every legacy item kind.
    public let itemID: String?

    public init(
        transferID: String, kind: TransferItemKind, chunkIndex: Int, itemID: String? = nil
    ) {
        self.transferID = transferID
        self.kind = kind
        self.chunkIndex = chunkIndex
        self.itemID = itemID
    }

    private enum CodingKeys: String, CodingKey {
        case transferID, kind, chunkIndex, itemID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transferID = try c.decode(String.self, forKey: .transferID)
        kind = try c.decode(TransferItemKind.self, forKey: .kind)
        chunkIndex = try c.decode(Int.self, forKey: .chunkIndex)
        itemID = try c.decodeIfPresent(String.self, forKey: .itemID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(transferID, forKey: .transferID)
        try c.encode(kind, forKey: .kind)
        try c.encode(chunkIndex, forKey: .chunkIndex)
        try c.encodeIfPresent(itemID, forKey: .itemID)
    }
}

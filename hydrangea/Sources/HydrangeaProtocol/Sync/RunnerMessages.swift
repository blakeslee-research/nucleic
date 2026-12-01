import Foundation

// Wire types for the Hydrangea runner (docs/HYDRANGEA_RUNNER.md §5–6): intelligence
// delegation (a cloud host asking an Apple-Intelligence-capable device to run one
// `IntelligenceProviding` call) and the credential mesh (devices sealing agent/platform
// credentials directly to a runner, mirroring the set across the group, and electing one
// refresher per credential kind). All additive and capability-gated per MESH_TRANSFER's
// locked invariants.

// MARK: - Intelligence delegation

/// What kind of intelligence work a host is delegating (mirrors `IntelligenceProviding`'s
/// methods). Raw-string-backed for forward compatibility — a future kind decodes to its raw
/// value rather than throwing, and an executor that doesn't recognize one answers with an
/// error result rather than crashing the stream.
public struct IntelligenceRequestKind: RawRepresentable, Sendable, Codable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let classifyTurn = IntelligenceRequestKind(rawValue: "classifyTurn")
    public static let sessionName = IntelligenceRequestKind(rawValue: "sessionName")
    public static let summarizeSession = IntelligenceRequestKind(rawValue: "summarizeSession")
    public static let summarizeTodos = IntelligenceRequestKind(rawValue: "summarizeTodos")
    public static let summarizeTodo = IntelligenceRequestKind(rawValue: "summarizeTodo")
    public static let triageTodos = IntelligenceRequestKind(rawValue: "triageTodos")
    public static let summarizeBashCommand = IntelligenceRequestKind(rawValue: "summarizeBashCommand")
    public static let mergeBashSummaries = IntelligenceRequestKind(rawValue: "mergeBashSummaries")
    public static let summarizeToolFamily = IntelligenceRequestKind(rawValue: "summarizeToolFamily")
    public static let updateTrunkSummary = IntelligenceRequestKind(rawValue: "updateTrunkSummary")
    public static let auditHostExecReason = IntelligenceRequestKind(rawValue: "auditHostExecReason")
    public static let classifyPromptPurpose = IntelligenceRequestKind(rawValue: "classifyPromptPurpose")
    public static let classifyReplyPurpose = IntelligenceRequestKind(rawValue: "classifyReplyPurpose")
}

/// One delegated intelligence call (`HostMsg.intelligenceRequest`), pushed by a host that
/// advertised `WireCapabilities.canDelegateIntelligence` to a client that advertised
/// `WireClientCapabilities.canProvideIntelligence`. Inputs are plain strings (the provider
/// methods are string-in/string-out at heart); the executor maps `kind` onto its local
/// `IntelligenceProviding` (the AFM queue on a Mac/iPhone) and answers with
/// `ClientMsg.intelligenceResult` carrying the same `id`. Content-minimal by design: the host
/// sends exactly the text the provider method needs, never whole transcripts.
public struct WireIntelligenceRequest: Sendable, Codable, Equatable {
    public let id: String
    public let kind: IntelligenceRequestKind
    /// Positional inputs for the kind (e.g. `[lastReply]` for `classifyTurn`, the command list
    /// for `mergeBashSummaries`).
    public let inputs: [String]
    /// Optional secondary context (e.g. the digest for `sessionName(fromFirstMessage:context:)`).
    public let context: String?
    /// How long the host will wait before falling back to heuristics. Advisory.
    public let deadlineSeconds: Double?
    /// How urgent this job is (`IntelligencePriority`) — drives the mesh queue's ordering and
    /// its device-class placement gate (the two highest tiers never run on an iPhone/iPad), and
    /// the executor's slot on its local AFM queue. Omitted ⇒ background.
    public let priority: IntelligencePriority?

    public init(
        id: String, kind: IntelligenceRequestKind, inputs: [String],
        context: String? = nil, deadlineSeconds: Double? = nil,
        priority: IntelligencePriority? = nil
    ) {
        self.id = id
        self.kind = kind
        self.inputs = inputs
        self.context = context
        self.deadlineSeconds = deadlineSeconds
        self.priority = priority
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, inputs, context, deadlineSeconds, priority
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = try c.decode(IntelligenceRequestKind.self, forKey: .kind)
        self.inputs = try c.decodeIfPresent([String].self, forKey: .inputs) ?? []
        self.context = try c.decodeIfPresent(String.self, forKey: .context)
        self.deadlineSeconds = try c.decodeIfPresent(Double.self, forKey: .deadlineSeconds)
        self.priority = try c.decodeIfPresent(IntelligencePriority.self, forKey: .priority)
    }
}

/// The executor's answer (`ClientMsg.intelligenceResult`), keyed by the request `id`. `outputs`
/// is positional like `inputs` (one line for most kinds; per-item lines for the batch kinds).
/// A device that can't serve the kind (model off, unknown kind, timeout) answers with `error`
/// set so the host falls back to heuristics immediately instead of waiting out the deadline.
public struct WireIntelligenceResult: Sendable, Codable, Equatable {
    public let id: String
    public let outputs: [String]
    public let error: String?

    public init(id: String, outputs: [String] = [], error: String? = nil) {
        self.id = id
        self.outputs = outputs
        self.error = error
    }

    private enum CodingKeys: String, CodingKey { case id, outputs, error }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.outputs = try c.decodeIfPresent([String].self, forKey: .outputs) ?? []
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

// MARK: - Remote project creation

/// `ClientMsg.createProject` (CLOUD_RUNTIME §4.3; HYDRANGEA_RUNNER §0.2 item 1): ask a host to
/// clone a git repository and register it as a project — the verb that lets a device seed work
/// onto a fresh runner, whose store starts empty (`startChat` needs an existing project and
/// transfer import rejects unknown ones). Works against any host advertising
/// `WireCapabilities.canCreateProjects`; the clone lands as a Nucleic-controlled repo. Errors
/// come back as `HostMsg.error`; success surfaces through the dashboard broadcast carrying the
/// new project.
/// Everything a receiving host needs to reproduce a project from pinned Hydrangea content instead
/// of cloning it, carried on `ClientMsg.createProject` beside an empty `gitURL`.
public struct WireHydrangeaMaterializeSource: Sendable, Codable, Equatable {
    public let project: ProjectDescriptor
    public let pin: HydrangeaMaterializationPin
    /// Credential-stripped URL for explicit degraded clone fallback. Current senders leave it nil:
    /// a failed materialization is terminal on the destination and the origin re-places the chat
    /// (HYDRANGEA_MATERIALIZATION §5.8). Still decoded so an older origin's request is readable.
    public let fallbackCloneURL: String?
    /// Stable for every retry of this acquisition on this host.
    public let acquisitionRequestID: String
    /// Ordered origin-first source device IDs; duplicates are removed by the sender.
    public let sourceCandidates: [String]
    /// Project key generations the origin sealed to this destination because it had consented to
    /// that Mac opening the project and the Mac advertised no custody of its own (§5.1). Empty
    /// when the destination already holds the keys. Omitted from the wire when empty.
    public let sealedProjectKeys: [WireHydrangeaSealedProjectKey]

    public init(
        project: ProjectDescriptor, pin: HydrangeaMaterializationPin,
        fallbackCloneURL: String? = nil, acquisitionRequestID: String,
        sourceCandidates: [String],
        sealedProjectKeys: [WireHydrangeaSealedProjectKey] = []
    ) {
        self.project = project
        self.pin = pin
        self.fallbackCloneURL = fallbackCloneURL
        self.acquisitionRequestID = acquisitionRequestID
        self.sourceCandidates = sourceCandidates
        self.sealedProjectKeys = sealedProjectKeys
    }

    private enum CodingKeys: String, CodingKey {
        case project, pin, fallbackCloneURL, acquisitionRequestID, sourceCandidates
        case sealedProjectKeys
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.project = try c.decode(ProjectDescriptor.self, forKey: .project)
        self.pin = try c.decode(HydrangeaMaterializationPin.self, forKey: .pin)
        self.fallbackCloneURL = try c.decodeIfPresent(String.self, forKey: .fallbackCloneURL)
        self.acquisitionRequestID = try c.decode(String.self, forKey: .acquisitionRequestID)
        self.sourceCandidates = try c.decode([String].self, forKey: .sourceCandidates)
        self.sealedProjectKeys = try c.decodeIfPresent(
            [WireHydrangeaSealedProjectKey].self, forKey: .sealedProjectKeys) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(project, forKey: .project)
        try c.encode(pin, forKey: .pin)
        try c.encodeIfPresent(fallbackCloneURL, forKey: .fallbackCloneURL)
        try c.encode(acquisitionRequestID, forKey: .acquisitionRequestID)
        try c.encode(sourceCandidates, forKey: .sourceCandidates)
        if !sealedProjectKeys.isEmpty {
            try c.encode(sealedProjectKeys, forKey: .sealedProjectKeys)
        }
    }
}

/// One project key generation sealed by the origin Mac to a destination Mac's device sealing key
/// (`SealedCredentialBox`), riding a single materialization request. The AAD binds the box to
/// this exact project, generation, destination, source and acquisition, so a box lifted from one
/// request opens nowhere else. A delivered key is foreign on the destination: it is never escrowed
/// to that device's iCloud Keychain and never re-sealed to that device's runners.
public struct WireHydrangeaSealedProjectKey: Sendable, Codable, Equatable {
    public let projectUUID: UUID
    public let generation: UInt64
    public let box: SealedCredentialBox

    public init(projectUUID: UUID, generation: UInt64, box: SealedCredentialBox) {
        self.projectUUID = projectUUID
        self.generation = generation
        self.box = box
    }

    public static let purpose = "nucleic-hydrangea-project-key-delivery-v1"

    /// The additional data both ends feed the box: each field as a 4-byte big-endian length then
    /// its UTF-8 bytes, so no field value can be confused with a field boundary.
    public static func additionalData(
        projectUUID: UUID, generation: UInt64, destinationDeviceID: String,
        sourceDeviceID: String, acquisitionRequestID: String
    ) -> Data {
        var data = Data()
        for field in [
            purpose,
            projectUUID.uuidString.lowercased(),
            String(generation),
            destinationDeviceID,
            sourceDeviceID,
            acquisitionRequestID,
        ] {
            let bytes = Data(field.utf8)
            var length = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(bytes)
        }
        return data
    }
}

public struct WireCreateProjectRequest: Sendable, Codable, Equatable {
    /// The git URL to clone (https or scp-style ssh). Exactly `""` for a materialization request.
    public let gitURL: String
    /// The branch to check out; nil ⇒ the remote's default branch.
    public let branch: String?
    /// Display name for the project; nil/empty ⇒ derived from the URL's repo folder name.
    public let name: String?
    /// Client-chosen correlation id, echoed back in `HostMsg.projectCreated` so the requesting
    /// UI can match the outcome to its in-flight sheet. Optional — a fire-and-forget caller
    /// (boot tooling, scripts) can omit it and rely on the dashboard broadcast alone.
    ///
    /// Required, and equal to `materialize.acquisitionRequestID`, on a materialization request.
    public let requestID: String?
    /// Nonnil exactly when this is a materialization rather than a clone.
    public let materialize: WireHydrangeaMaterializeSource?

    public init(
        gitURL: String, branch: String? = nil, name: String? = nil,
        requestID: String? = nil,
        materialize: WireHydrangeaMaterializeSource? = nil
    ) {
        self.gitURL = gitURL
        self.branch = branch
        self.name = name
        self.requestID = requestID
        self.materialize = materialize
    }

    private enum CodingKeys: String, CodingKey {
        case gitURL, branch, name, requestID, materialize
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.gitURL = try c.decode(String.self, forKey: .gitURL)
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch)
        self.name = try c.decodeIfPresent(String.self, forKey: .name)
        self.requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        self.materialize = try c.decodeIfPresent(
            WireHydrangeaMaterializeSource.self, forKey: .materialize)
    }
}

/// The outcome of a `ClientMsg.createProject` (`HostMsg.projectCreated`), correlated by the
/// request's `requestID`. Success carries the registered project's id + display name (the full
/// row arrives via the dashboard broadcast); failure carries `error` and no project. Sent only
/// to the requesting connection — other devices learn the project from the dashboard push.
public struct WireProjectCreated: Sendable, Codable, Equatable {
    public let requestID: String?
    public let projectID: ProjectID?
    public let name: String?
    /// Human-readable failure (clone failed, bad URL, …); nil on success.
    public let error: String?
    /// How the host came to hold the project. Nil from a pre-slice-3 peer; a new successful
    /// receiver returns `.materialized` or `.cloned`.
    public let acquisition: HydrangeaProjectAcquisition?

    public init(
        requestID: String?, projectID: ProjectID? = nil, name: String? = nil,
        error: String? = nil, acquisition: HydrangeaProjectAcquisition? = nil
    ) {
        self.requestID = requestID
        self.projectID = projectID
        self.name = name
        self.error = error
        self.acquisition = acquisition
    }

    private enum CodingKeys: String, CodingKey {
        case requestID, projectID, name, error, acquisition
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        self.projectID = try c.decodeIfPresent(ProjectID.self, forKey: .projectID)
        self.name = try c.decodeIfPresent(String.self, forKey: .name)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.acquisition = try c.decodeIfPresent(
            HydrangeaProjectAcquisition.self, forKey: .acquisition)
    }
}

// MARK: - Pool credential on the mesh (docs/HYDRANGEA_RUNNER.md §8, §0.2 item 4)

/// The owner's runner-pool credential riding the mesh: pushed post-hello to control-scope
/// peers (`HostMsg.runnerPoolCredential`) the way relay memberships are, so every trusted
/// device manages the SAME pool — rather than PoP-enrolling its own, which rotates the secret
/// out from under whoever shared it. Receivers converge on `updatedAt` (newest wins), the
/// mesh's usual monotonic-merge discipline.
public struct WireRunnerPoolCredential: Sendable, Codable, Equatable {
    /// `sha256(enrolling device's static key)` — which pool this credential manages.
    public let poolID: String
    public let secret: String
    /// Control-plane base URL override (dev/self-host); nil ⇒ production.
    public let url: String?
    /// When this revision was minted (enrollment/rotation time) — the merge key.
    public let updatedAt: Date

    public init(poolID: String, secret: String, url: String? = nil, updatedAt: Date) {
        self.poolID = poolID
        self.secret = secret
        self.url = url
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey { case poolID = "poolId", secret, url, updatedAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.poolID = try c.decode(String.self, forKey: .poolID)
        self.secret = try c.decode(String.self, forKey: .secret)
        self.url = try c.decodeIfPresent(String.self, forKey: .url)
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }
}

// MARK: - Credential mesh

/// What a mirrored credential record is (docs/HYDRANGEA_RUNNER.md §6). Raw-string-backed so
/// new kinds ride through old devices' manifests untouched. The payload each kind carries is
/// exactly what the local sandbox seeding uses today (SessionController's per-turn seeding):
/// the Claude OAuth keychain JSON, `~/.codex/auth.json`, agent home files, API keys, the
/// GitHub token.
public struct CredentialKind: RawRepresentable, Sendable, Codable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let claudeOAuth = CredentialKind(rawValue: "claude-oauth")
    public static let anthropicAPIKey = CredentialKind(rawValue: "anthropic-api-key")
    public static let codexAuth = CredentialKind(rawValue: "codex-auth")
    public static let openAIAPIKey = CredentialKind(rawValue: "openai-api-key")
    public static let grokConfig = CredentialKind(rawValue: "grok-config")
    /// `~/.grok/auth.json` — the actual x.ai subscription credential. Distinct from
    /// ``grokConfig``, which mirrors `config.toml` (model prefs, no secret) and so can't
    /// credential anything on its own.
    public static let grokAuth = CredentialKind(rawValue: "grok-auth")
    public static let xaiAPIKey = CredentialKind(rawValue: "xai-api-key")
    public static let githubToken = CredentialKind(rawValue: "github-token")
    /// The user's whole Managed Git identity (Settings ▸ Git): the auth mode, its secret(s) —
    /// an HTTPS token, a user `.ssh` key + passphrase, or the Nucleic-managed key — and the
    /// signing/force-SSH/commit-identity flags, JSON-encoded. Unlike the file-native kinds this
    /// lands into the runner's credential store + defaults so `GitHubCredentialConfig.current()`
    /// resolves exactly as on the Mac, and every git op (clone, push, PR, commit signing) behaves
    /// identically (docs/HYDRANGEA_RUNNER.md §6).
    public static let gitCredentialBundle = CredentialKind(rawValue: "git-credential-bundle")
    public static let hydrangeaProjectKeyBundle =
        CredentialKind(rawValue: "hydrangea-project-key-bundle")
}

/// The vault entry family (credential vault plan §3.3, §6.1.4 W1): `vault-entry/<lowercase uuid>`, one kind per entry.
extension CredentialKind {
    public static let vaultEntryPrefix = "vault-entry/"

    /// `vault-entry/` + `id.uuidString.lowercased()`.
    public static func vaultEntry(_ id: UUID) -> CredentialKind {
        CredentialKind(rawValue: vaultEntryPrefix + id.uuidString.lowercased())
    }

    /// `rawValue.hasPrefix(vaultEntryPrefix)`. True for a malformed suffix too, so a malformed vault kind is routed to the
    /// vault (and refused there, row S2) and filtered by the transport like any other vault kind, never handed to an app
    /// delegate or sent to a peer without `canHoldVaultEntries`.
    public var isVaultEntry: Bool { rawValue.hasPrefix(Self.vaultEntryPrefix) }

    /// The id when the suffix is exactly a lowercase canonical UUID (36 characters; `UUID(uuidString:)` succeeds and its
    /// `uuidString.lowercased()` equals the suffix). nil otherwise, including for every kind that is not a vault kind.
    public var vaultEntryID: UUID? {
        guard isVaultEntry else { return nil }
        let suffix = String(rawValue.dropFirst(Self.vaultEntryPrefix.count))
        guard suffix.utf8.count == 36, let id = UUID(uuidString: suffix),
            id.uuidString.lowercased() == suffix
        else { return nil }
        return id
    }
}

public enum HydrangeaProjectKeyBundleValidationError: Error, Sendable, Equatable {
    case unsupportedVersion(Int)
    case emptyProducerDeviceID
    case invalidProducerRevision(UInt64)
    case duplicateProject(UUID)
    case duplicateGeneration(projectUUID: UUID, generation: UInt64)
    case invalidGeneration(projectUUID: UUID, generation: UInt64)
    case invalidKeyLength(projectUUID: UUID, generation: UInt64, actual: Int)
    case revokedAtWithoutRevokedThroughGeneration(UUID)
    case unavailableActiveGeneration(projectUUID: UUID, generation: UInt64)
}

/// The one canonical plaintext record sealed to a runner for all project-key generations a
/// producer is authorized to distribute. It is never a manifest or presence payload.
public struct HydrangeaProjectKeyBundle: Sendable, Codable, Equatable {
    public struct Generation: Sendable, Codable, Equatable {
        public let generation: UInt64
        public let keyBytes: Data

        public init(generation: UInt64, keyBytes: Data) {
            self.generation = generation
            self.keyBytes = keyBytes
        }

        private enum CodingKeys: String, CodingKey { case generation, keyBytes }
    }

    public struct Project: Sendable, Codable, Equatable {
        public let projectUUID: UUID
        public let generations: [Generation]
        public let activeGeneration: UInt64
        public let revisedAt: Date
        public let revokedThroughGeneration: UInt64?
        public let revokedAt: Date?

        public init(
            projectUUID: UUID,
            generations: [Generation],
            activeGeneration: UInt64,
            revisedAt: Date,
            revokedThroughGeneration: UInt64? = nil,
            revokedAt: Date? = nil
        ) {
            self.projectUUID = projectUUID
            self.generations = generations.sorted { $0.generation < $1.generation }
            self.activeGeneration = activeGeneration
            self.revisedAt = revisedAt
            self.revokedThroughGeneration = revokedThroughGeneration
            self.revokedAt = revokedAt
        }

        private enum CodingKeys: String, CodingKey {
            case projectUUID, generations, activeGeneration, revisedAt
            case revokedThroughGeneration, revokedAt
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                projectUUID: try container.decode(UUID.self, forKey: .projectUUID),
                generations: try container.decode([Generation].self, forKey: .generations),
                activeGeneration: try container.decode(UInt64.self, forKey: .activeGeneration),
                revisedAt: try container.decode(Date.self, forKey: .revisedAt),
                revokedThroughGeneration: try container.decodeIfPresent(
                    UInt64.self, forKey: .revokedThroughGeneration),
                revokedAt: try container.decodeIfPresent(Date.self, forKey: .revokedAt))
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(projectUUID, forKey: .projectUUID)
            try container.encode(
                generations.sorted { $0.generation < $1.generation }, forKey: .generations)
            try container.encode(activeGeneration, forKey: .activeGeneration)
            try container.encode(revisedAt, forKey: .revisedAt)
            try container.encodeIfPresent(
                revokedThroughGeneration, forKey: .revokedThroughGeneration)
            try container.encodeIfPresent(revokedAt, forKey: .revokedAt)
        }
    }

    public let v: Int
    public let producerDeviceID: String
    public let producerRevision: UInt64
    public let revisedAt: Date
    public let projects: [Project]

    public init(
        v: Int = 1,
        producerDeviceID: String,
        producerRevision: UInt64,
        revisedAt: Date,
        projects: [Project]
    ) {
        self.v = v
        self.producerDeviceID = producerDeviceID
        self.producerRevision = producerRevision
        self.revisedAt = revisedAt
        self.projects = projects.sorted { lhs, rhs in
            lhs.projectUUID.uuidString.uppercased() < rhs.projectUUID.uuidString.uppercased()
        }
    }

    private enum CodingKeys: String, CodingKey {
        case v, producerDeviceID, producerRevision, revisedAt, projects
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let v = try container.decode(Int.self, forKey: .v)
        let producerDeviceID = try container.decode(String.self, forKey: .producerDeviceID)
        let producerRevision = try container.decode(UInt64.self, forKey: .producerRevision)
        let revisedAt = try container.decode(Date.self, forKey: .revisedAt)
        let projects = try container.decode([Project].self, forKey: .projects)
        try Self.validate(
            v: v,
            producerDeviceID: producerDeviceID,
            producerRevision: producerRevision,
            projects: projects)
        self.init(
            v: v,
            producerDeviceID: producerDeviceID,
            producerRevision: producerRevision,
            revisedAt: revisedAt,
            projects: projects)
    }

    public func encode(to encoder: Encoder) throws {
        try Self.validate(
            v: v,
            producerDeviceID: producerDeviceID,
            producerRevision: producerRevision,
            projects: projects)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(producerDeviceID, forKey: .producerDeviceID)
        try container.encode(producerRevision, forKey: .producerRevision)
        try container.encode(revisedAt, forKey: .revisedAt)
        try container.encode(projects.sorted { lhs, rhs in
            lhs.projectUUID.uuidString.uppercased() < rhs.projectUUID.uuidString.uppercased()
        }, forKey: .projects)
    }

    /// The only supported plaintext encoding for this credential kind.
    public func encoded() throws -> Data {
        try ProtocolJSON.encode(self)
    }

    /// Decode and validate canonical bundle semantics. Re-encoding the result is byte-stable.
    public static func decode(_ data: Data) throws -> HydrangeaProjectKeyBundle {
        try ProtocolJSON.decode(HydrangeaProjectKeyBundle.self, from: data)
    }

    private static func validate(
        v: Int, producerDeviceID: String, producerRevision: UInt64, projects: [Project]
    ) throws {
        guard v == 1 else {
            throw HydrangeaProjectKeyBundleValidationError.unsupportedVersion(v)
        }
        guard !producerDeviceID.isEmpty else {
            throw HydrangeaProjectKeyBundleValidationError.emptyProducerDeviceID
        }
        // Revision 0 is the producer inventory's "nothing recorded yet" sentinel; every exported
        // bundle starts at revision 1 (§2.4), including an empty all-tombstone projection.
        guard producerRevision > 0 else {
            throw HydrangeaProjectKeyBundleValidationError.invalidProducerRevision(
                producerRevision)
        }

        var projectUUIDs: Set<UUID> = []
        for project in projects {
            guard projectUUIDs.insert(project.projectUUID).inserted else {
                throw HydrangeaProjectKeyBundleValidationError.duplicateProject(
                    project.projectUUID)
            }
            guard project.activeGeneration > 0 else {
                throw HydrangeaProjectKeyBundleValidationError.invalidGeneration(
                    projectUUID: project.projectUUID, generation: project.activeGeneration)
            }
            if let revokedThroughGeneration = project.revokedThroughGeneration,
               revokedThroughGeneration == 0
            {
                throw HydrangeaProjectKeyBundleValidationError.invalidGeneration(
                    projectUUID: project.projectUUID, generation: revokedThroughGeneration)
            }
            if project.revokedAt != nil, project.revokedThroughGeneration == nil {
                throw HydrangeaProjectKeyBundleValidationError
                    .revokedAtWithoutRevokedThroughGeneration(project.projectUUID)
            }

            var generationNumbers: Set<UInt64> = []
            for generation in project.generations {
                guard generation.generation > 0 else {
                    throw HydrangeaProjectKeyBundleValidationError.invalidGeneration(
                        projectUUID: project.projectUUID, generation: generation.generation)
                }
                guard generationNumbers.insert(generation.generation).inserted else {
                    throw HydrangeaProjectKeyBundleValidationError.duplicateGeneration(
                        projectUUID: project.projectUUID, generation: generation.generation)
                }
                guard generation.keyBytes.count == 32 else {
                    throw HydrangeaProjectKeyBundleValidationError.invalidKeyLength(
                        projectUUID: project.projectUUID,
                        generation: generation.generation,
                        actual: generation.keyBytes.count)
                }
            }

            let unsuppressed = generationNumbers.filter {
                $0 > (project.revokedThroughGeneration ?? 0)
            }
            if unsuppressed.isEmpty {
                guard let revokedThroughGeneration = project.revokedThroughGeneration,
                      project.activeGeneration <= revokedThroughGeneration
                else {
                    throw HydrangeaProjectKeyBundleValidationError.unavailableActiveGeneration(
                        projectUUID: project.projectUUID, generation: project.activeGeneration)
                }
            } else if !unsuppressed.contains(project.activeGeneration) {
                throw HydrangeaProjectKeyBundleValidationError.unavailableActiveGeneration(
                    projectUUID: project.projectUUID, generation: project.activeGeneration)
            }
        }
    }
}

/// One manifest entry: which credential a device holds, how fresh it is, and where it came
/// from — never the secret bytes. Mirroring converges on `updatedAt` (latest wins per kind),
/// the same monotonic-merge discipline as mesh roster gossip.
public struct CredentialRecordDescriptor: Sendable, Codable, Equatable {
    public let kind: CredentialKind
    public let updatedAt: Date
    /// The device that produced this revision (initial capture or a refresh).
    public let provenanceDeviceID: String

    public init(kind: CredentialKind, updatedAt: Date, provenanceDeviceID: String) {
        self.kind = kind
        self.updatedAt = updatedAt
        self.provenanceDeviceID = provenanceDeviceID
    }
}

/// The refresh lease: which mesh member runs token refreshes for one credential kind, so a
/// rotating refresh token is only ever advanced by ONE writer (concurrent refreshers revoke
/// each other — the exact race the Codex api-key mode exists to dodge). Gossiped inside the
/// manifest; `merged` below is the group-wide arbitration rule.
public struct CredentialRefreshLease: Sendable, Codable, Equatable {
    public let kind: CredentialKind
    public let holderDeviceID: String
    public let acquiredAt: Date
    public let expiresAt: Date

    public init(kind: CredentialKind, holderDeviceID: String, acquiredAt: Date, expiresAt: Date) {
        self.kind = kind
        self.holderDeviceID = holderDeviceID
        self.acquiredAt = acquiredAt
        self.expiresAt = expiresAt
    }

    /// Whether this lease still binds at `now`.
    public func isLive(at now: Date) -> Bool { now < expiresAt }

    /// Deterministic arbitration between two claims on the same kind: a live lease beats a dead
    /// one; between two live leases the *earlier* claim wins (first writer keeps the lease —
    /// stability over freshness, so a flapping device can't steal it), with the lower device ID
    /// breaking exact ties. Everyone applying this rule converges on one holder.
    public static func merged(
        _ a: CredentialRefreshLease?, _ b: CredentialRefreshLease?, at now: Date
    ) -> CredentialRefreshLease? {
        switch (a, b) {
        case (nil, nil): return nil
        case (let one?, nil): return one.isLive(at: now) ? one : nil
        case (nil, let one?): return one.isLive(at: now) ? one : nil
        case (let x?, let y?):
            switch (x.isLive(at: now), y.isLive(at: now)) {
            case (true, false): return x
            case (false, true): return y
            case (false, false): return nil
            case (true, true):
                if x.acquiredAt != y.acquiredAt { return x.acquiredAt < y.acquiredAt ? x : y }
                return x.holderDeviceID <= y.holderDeviceID ? x : y
            }
        }
    }
}

/// A credential kind was deleted mesh-wide (key deletion from any device — the follow-up to
/// remote agent sign-in). Propagates like a mesh roster tombstone: `deletedAt`-monotonic per
/// kind, so a stale holder's manifest or provision can never resurrect what the user removed —
/// only a *genuinely newer* login (its record `updatedAt` after `deletedAt`) wins again.
///
/// A holder that applies a tombstone and finds its own copy stamped *fresher* than `deletedAt`
/// (Claude's `updatedAt` is the token's future `expiresAt`) bumps `deletedAt` past that copy's
/// freshness before re-gossiping — the tombstone absorbs the freshness of everything it
/// deletes, so convergence never depends on the deleting device knowing every holder's stamp.
public struct CredentialTombstone: Sendable, Codable, Equatable {
    public let kind: CredentialKind
    /// When the deletion takes effect — the monotonic merge key. Any credential record whose
    /// `updatedAt` is at or before this instant is suppressed (not landed, not manifested,
    /// not provisioned).
    public let deletedAt: Date
    /// The device that performed (or last bumped) the deletion. Informational.
    public let originDeviceID: String

    public init(kind: CredentialKind, deletedAt: Date, originDeviceID: String) {
        self.kind = kind
        self.deletedAt = deletedAt
        self.originDeviceID = originDeviceID
    }

    private enum CodingKeys: String, CodingKey { case kind, deletedAt, originDeviceID }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decode(CredentialKind.self, forKey: .kind)
        self.deletedAt = try c.decode(Date.self, forKey: .deletedAt)
        self.originDeviceID = try c.decodeIfPresent(String.self, forKey: .originDeviceID) ?? ""
    }

    /// Whether this tombstone suppresses a credential revision stamped `updatedAt`: deleted-at
    /// wins ties, so re-provisioning the exact revision that was deleted stays dead; only a
    /// strictly newer login resurrects the kind.
    public func suppresses(recordUpdatedAt: Date) -> Bool {
        recordUpdatedAt <= deletedAt
    }

    /// This tombstone, extended to also cover a local copy stamped `freshness` (a holder
    /// applying the deletion absorbs its copy's stamp so no other stale holder can resurrect
    /// it). No-op when the tombstone already covers it.
    public func absorbing(freshness: Date) -> CredentialTombstone {
        guard freshness >= deletedAt else { return self }
        return CredentialTombstone(
            kind: kind, deletedAt: freshness.addingTimeInterval(1), originDeviceID: originDeviceID)
    }

    /// Deterministic per-kind arbitration: the later `deletedAt` wins (a bump supersedes the
    /// original), the lower origin id breaking exact ties — everyone converges on one stone.
    public static func merged(
        _ a: CredentialTombstone?, _ b: CredentialTombstone?
    ) -> CredentialTombstone? {
        switch (a, b) {
        case (nil, nil): return nil
        case (let one?, nil), (nil, let one?): return one
        case (let x?, let y?):
            if x.deletedAt != y.deletedAt { return x.deletedAt > y.deletedAt ? x : y }
            return x.originDeviceID <= y.originDeviceID ? x : y
        }
    }

    /// Merge two tombstone sets per kind (idempotent, order-independent).
    public static func merged(
        _ a: [CredentialTombstone], _ b: [CredentialTombstone]
    ) -> [CredentialTombstone] {
        var byKind: [CredentialKind: CredentialTombstone] = [:]
        for stone in a + b {
            byKind[stone.kind] = merged(byKind[stone.kind], stone)
        }
        return byKind.values.sorted { $0.kind.rawValue < $1.kind.rawValue }
    }
}

/// A device's view of the mirrored credential set: descriptors (no secrets) plus the refresh
/// leases it knows. Pushed via `ClientMsg.credentialManifest` (gated on
/// `WireCapabilities.canReceiveSealedCredentials`) so a runner knows what it can ask for and
/// who refreshes what. Merging is per-kind `updatedAt`-monotonic and idempotent.
public struct CredentialManifest: Sendable, Codable, Equatable {
    public let records: [CredentialRecordDescriptor]
    public let leases: [CredentialRefreshLease]
    /// This device's own credential-sealing X25519 public key (32 bytes), so a runner that
    /// rotates a token can seal the new revision *back* to this device (`HostMsg.credentialUpdate`
    /// — the cloud analogue of `syncClaudeLoginBack`). Distinct from the Noise identity, like the
    /// runner's own sealing key. Optional (decode-defaulted) — a device that only ever *provides*
    /// credentials, never receiving updates, may omit it.
    public let sealingPublicKey: Data?
    /// Mesh-wide credential deletions this device knows (decode-defaulted — a manifest from a
    /// device that predates deletion omits it). Riding the manifest is what makes a tombstone
    /// resurrection-proof against stale holders: the receiving host merges these before it ever
    /// trusts the manifest's `records`.
    public let tombstones: [CredentialTombstone]
    /// Highest bundle revision durably merged from each producer Mac. Optional and omitted when
    /// unavailable so every pre-ack manifest keeps its exact encoding. A producer trusts only the
    /// entry under its own authenticated device id; aggregate timestamps cannot acknowledge it.
    public let landedProjectKeyRevisions: [String: UInt64]?

    public init(
        records: [CredentialRecordDescriptor] = [], leases: [CredentialRefreshLease] = [],
        sealingPublicKey: Data? = nil, tombstones: [CredentialTombstone] = [],
        landedProjectKeyRevisions: [String: UInt64]? = nil
    ) {
        self.records = records
        self.leases = leases
        self.sealingPublicKey = sealingPublicKey
        self.tombstones = tombstones
        self.landedProjectKeyRevisions = landedProjectKeyRevisions
    }

    private enum CodingKeys: String, CodingKey {
        case records, leases, sealingPublicKey, tombstones, landedProjectKeyRevisions
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.records = try c.decodeIfPresent([CredentialRecordDescriptor].self, forKey: .records) ?? []
        self.leases = try c.decodeIfPresent([CredentialRefreshLease].self, forKey: .leases) ?? []
        self.sealingPublicKey = try c.decodeIfPresent(Data.self, forKey: .sealingPublicKey)
        self.tombstones = try c.decodeIfPresent([CredentialTombstone].self, forKey: .tombstones) ?? []
        self.landedProjectKeyRevisions = try c.decodeIfPresent(
            [String: UInt64].self, forKey: .landedProjectKeyRevisions)
    }
}

extension CredentialManifest {
    /// The manifest without `vault-entry/` descriptors, leases and tombstones; every other field unchanged. What a device
    /// sends a peer that did not advertise `canHoldVaultEntries`, and what the node hands the app's credential delegate.
    package func removingVaultEntryKinds() -> CredentialManifest {
        CredentialManifest(
            records: records.filter { !$0.kind.isVaultEntry },
            leases: leases.filter { !$0.kind.isVaultEntry },
            sealingPublicKey: sealingPublicKey,
            tombstones: tombstones.filter { !$0.kind.isVaultEntry },
            landedProjectKeyRevisions: landedProjectKeyRevisions)
    }
}

/// A host asking connected devices for credentials it lacks (`HostMsg.credentialNeeded`):
/// which kinds, and the X25519 public key to seal them to. The sealing key is generated inside
/// the runner at provisioning (distinct from its Noise identity, so credentials can be
/// re-sealed across identity rotation) and every ciphertext binds to it — the relay and the
/// runner control plane only ever carry sealed boxes (docs/HYDRANGEA_RUNNER.md §6).
public struct WireCredentialNeed: Sendable, Codable, Equatable {
    public let kinds: [CredentialKind]
    /// The host's credential-sealing X25519 public key (32 bytes).
    public let sealingPublicKey: Data

    public init(kinds: [CredentialKind], sealingPublicKey: Data) {
        self.kinds = kinds
        self.sealingPublicKey = sealingPublicKey
    }
}

/// One sealed credential revision in flight: the kind + freshness ride in the clear (they're
/// manifest metadata already) and are cryptographically bound to the ciphertext as AAD, so a
/// box can't be replayed as a different kind or re-dated.
public struct SealedCredentialRecord: Sendable, Codable, Equatable {
    public let kind: CredentialKind
    public let updatedAt: Date
    public let box: SealedCredentialBox
    /// The credential's lineage revision: when the material it descends from was deliberately
    /// established (a sign-in, a key being set), as opposed to `updatedAt`, which a rotation
    /// advances within one lineage. A receiver that tracks lineage lets a newer lineage replace
    /// whatever it holds and refuses an older one, then compares `updatedAt` only within the same
    /// lineage. `nil` ⇒ the sender doesn't track lineage; the receiver falls back to `updatedAt`.
    /// Optional/additive: omitted from the wire when nil.
    public let lineage: Date?

    public init(
        kind: CredentialKind, updatedAt: Date, box: SealedCredentialBox, lineage: Date? = nil
    ) {
        self.kind = kind
        self.updatedAt = updatedAt
        self.box = box
        self.lineage = lineage
    }

    /// The AAD both sides bind: the kind string. (The recipient key is already bound inside
    /// `SealedCredentialBox`'s KDF; the kind is what distinguishes records in one envelope.)
    public var additionalData: Data { Data(kind.rawValue.utf8) }
}

/// A batch of sealed records — `ClientMsg.credentialProvision` (device → host, answering a
/// `credentialNeeded` or proactively after a refresh) and `HostMsg.credentialUpdate` (host →
/// device, mirroring a rotation the runner itself performed, sealed to that device's own
/// sealing key from its last manifest).
public struct SealedCredentialEnvelope: Sendable, Codable, Equatable {
    public let records: [SealedCredentialRecord]

    public init(records: [SealedCredentialRecord]) {
        self.records = records
    }
}

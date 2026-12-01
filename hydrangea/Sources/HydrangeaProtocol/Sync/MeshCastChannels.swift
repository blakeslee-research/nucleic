import Foundation

/// The well-known cast channels and their payload types (mesh casting; `CastMessages.swift`).
/// Lives in NucleicProtocol so publisher (Mac/runner host) and every consumer (Mac UI, iOS)
/// share one set of constants and Codable shapes — channel names and `typeID` strings can
/// never drift between the two renderers.
///
/// A channel here is a *convention*, not a wire requirement: the transport carries any channel
/// string, and unknown channels relay/mirror through old builds untouched (payloads stay
/// opaque). Payload types follow the wire rules: additive fields only, `decodeIfPresent`
/// defaults, raw-string enums so unknown values round-trip.
public enum MeshCastChannel {
    /// Fleet activity feed — notable session events, mesh-wide. Stream.
    public static let activity = "activity"
    /// App-level messages between sessions/devices (host-mediated). Stream.
    public static let messages = "messages"
    /// Runner eligibility/capacity for mesh dispatch, latest per host. State (key = hostID).
    public static let runnerPresence = "runner.presence"
    /// A session's shared composer draft — the text every device's composer holds, plus who (if
    /// anyone) is editing it right now. State (key = sessionID): the entry locks other composers
    /// while `editing`, settles into them when the editor stops, and is tombstoned only when the
    /// draft is actually consumed (sent) or emptied.
    public static let composerTyping = "composer.typing"
    /// The credential vault's signed audit hash chain (credential vault plan §6.1), one `VaultAuditEvent` per cast. Stream,
    /// control scope. Served only to a member that advertised `canHoldVaultEntries` on its connection
    /// (`CastChannelRegistry.vaultAdmits`): a build without the bit would mirror it as an unknown channel and re-serve it
    /// under the default `.view` policy. No guest receives it in V2.
    public static let vaultAudit = "vault.audit"
}

/// Per-channel policy for mesh casting: how a channel converges, who may read it, and how much
/// of it is retained. Retention is **local policy, not wire state** — an origin and a mirror may
/// retain different amounts; the `CastCatchUp.reset`/floor mechanism absorbs the divergence.
/// Shared here (not in NucleicCore) because both renderers consult it: the Mac host enforces it
/// at publish/ingest/serve time, and the phone uses the same caps for its offline cast cache.
public struct CastChannelPolicy: Sendable, Equatable {
    /// The channel's declared mode; nil for an unknown channel (accept the incoming cast's own
    /// stamped mode, so a future feature's channel relays through this build untouched).
    public let mode: CastMode?
    /// The lowest `DeviceScope` a subscriber needs to receive this channel.
    public let minimumScope: DeviceScope
    /// Stream channels: max retained casts per origin (ignored for state).
    public let maxEvents: Int
    /// Stream channels: max retained age (ignored for state).
    public let maxAge: TimeInterval
    /// Publish-time guard — casts are signals, not blobs; big data rides the fetch verbs.
    public let maxPayloadBytes: Int

    public init(
        mode: CastMode?, minimumScope: DeviceScope = .view,
        maxEvents: Int = 500, maxAge: TimeInterval = 7 * 24 * 3600,
        maxPayloadBytes: Int = 64 * 1024
    ) {
        self.mode = mode
        self.minimumScope = minimumScope
        self.maxEvents = maxEvents
        self.maxAge = maxAge
        self.maxPayloadBytes = maxPayloadBytes
    }
}

/// The static channel table. Unknown channels get a conservative stream-ish default so casts
/// from newer builds mirror + re-serve through this one without it understanding them.
public enum CastChannelRegistry {
    public static func policy(for channel: String) -> CastChannelPolicy {
        switch channel {
        case MeshCastChannel.activity:
            return CastChannelPolicy(mode: .stream, maxEvents: 500, maxAge: 14 * 24 * 3600)
        case MeshCastChannel.messages:
            return CastChannelPolicy(mode: .stream, maxEvents: 200, maxAge: 24 * 3600)
        case MeshCastChannel.runnerPresence:
            return CastChannelPolicy(mode: .state)
        case MeshCastChannel.composerTyping:
            // Casts are signals: the streamed draft is truncated at publish time
            // (`ComposerTypingState.maxTextChars`), so the cap stays small.
            return CastChannelPolicy(mode: .state, maxPayloadBytes: 16 * 1024)
        case MeshCastChannel.vaultAudit:
            return CastChannelPolicy(
                mode: .stream, minimumScope: .control, maxEvents: 20_000, maxAge: 90 * 24 * 3600,
                maxPayloadBytes: 4096)
        default:
            return CastChannelPolicy(mode: nil)
        }
    }

    /// The lowest scope a subscriber needs for `channel` — deliberately synchronous/pure so the
    /// per-connection fanout filter can consult it without an actor hop.
    public static func minimumScope(for channel: String) -> DeviceScope {
        policy(for: channel).minimumScope
    }
}

extension CastChannelRegistry {
    /// The vault condition both cast fan-out sites add beside the scope test and T3's guest rule (credential vault plan
    /// §6.1.4 W1): true for every channel but `vault.audit`; for `vault.audit`, true only for a member (not a guest) that
    /// advertised `canHoldVaultEntries` on this connection. Pure, so the fan-out filter consults it without an actor hop.
    package static func vaultAdmits(channel: String, isGuest: Bool, holdsVaultEntries: Bool) -> Bool {
        guard channel == MeshCastChannel.vaultAudit else { return true }
        return !isGuest && holdsVaultEntries
    }
}

/// A cast payload type: paired CBOR encode/decode so publisher and consumer can never disagree
/// on the wire bytes. `decode` is nil-tolerant by design — an unknown `typeID` or an
/// undecodable payload is simply not this feature's cast.
public protocol CastPayload: Codable, Sendable {
    static var typeID: String { get }
}

extension CastPayload {
    /// The payload bytes a `publishCast` carries.
    public func encodedCastPayload() -> Data? { try? CBOREncoder().encode(self) }
    /// Decode a received cast, or nil when it isn't this payload type.
    public static func decode(_ cast: WireCast) -> Self? {
        guard cast.typeID == Self.typeID else { return nil }
        return try? CBORDecoder().decode(Self.self, from: cast.payload)
    }
}

// MARK: - Activity feed ("activity", stream)

/// One fleet-feed item — "session finished on Studio", "needs approval on the runner", …
/// `typeID` `"nucleic.feed.event.v1"`. The *origin* (which host this happened on) is the cast
/// envelope's `originHostID`, not repeated here; `hostName` is baked in only because phones
/// can't always resolve an id to a friendly name offline.
public struct FeedEvent: CastPayload, Equatable {
    public static let typeID = "nucleic.feed.event.v1"

    /// Raw-string-backed so an old build renders an unknown future kind generically instead of
    /// dropping the row.
    public struct Kind: RawRepresentable, Sendable, Codable, Equatable, Hashable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// A turn completed with the work done (disposition `.completed`).
        public static let finished = Kind(rawValue: "finished")
        /// A turn completed needing the user (disposition needs-you).
        public static let needsInput = Kind(rawValue: "needsInput")
        /// An approval surfaced (once per `ApprovalID`).
        public static let needsApproval = Kind(rawValue: "needsApproval")
        /// A user answered an approval — approved/denied it, or answered its question
        /// (once per resolved `ApprovalID`). The closing bookend to `needsApproval`.
        public static let responded = Kind(rawValue: "responded")
        /// The session's branch merged/landed.
        public static let shipped = Kind(rawValue: "shipped")
        /// The session moved to another Mac (source side).
        public static let transferredOut = Kind(rawValue: "transferredOut")
        /// The session arrived from another Mac (destination side).
        public static let transferredIn = Kind(rawValue: "transferredIn")
        /// A turn ended in an error (turn-level, not per error event).
        public static let error = Kind(rawValue: "error")
        /// A chat was mesh-dispatched onto this host.
        public static let dispatched = Kind(rawValue: "dispatched")
    }

    public let id: UUID
    public let kind: Kind
    public let sessionID: SessionID
    public let sessionTitle: String
    public let projectName: String
    /// The origin host's friendly name at publish time.
    public let hostName: String
    /// Kind-specific one-liner: approval title, truncated error summary, integrate mode,
    /// transfer destination. Never tool input/diff bytes (feeds are broadcast wide).
    public let detail: String?
    /// The approval to answer, when `kind == .needsApproval` (deep-link payload).
    public let approvalID: ApprovalID?
    /// For transfers/dispatch: the other host involved.
    public let counterpartHostID: String?
    public let counterpartHostName: String?
    public let at: Date

    public init(
        id: UUID = UUID(), kind: Kind, sessionID: SessionID, sessionTitle: String,
        projectName: String, hostName: String, detail: String? = nil,
        approvalID: ApprovalID? = nil, counterpartHostID: String? = nil,
        counterpartHostName: String? = nil, at: Date
    ) {
        self.id = id
        self.kind = kind
        self.sessionID = sessionID
        self.sessionTitle = sessionTitle
        self.projectName = projectName
        self.hostName = hostName
        self.detail = detail
        self.approvalID = approvalID
        self.counterpartHostID = counterpartHostID
        self.counterpartHostName = counterpartHostName
        self.at = at
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, sessionID, sessionTitle, projectName, hostName, detail
        case approvalID, counterpartHostID, counterpartHostName, at
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.kind = try c.decode(Kind.self, forKey: .kind)
        self.sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        self.sessionTitle = try c.decodeIfPresent(String.self, forKey: .sessionTitle) ?? ""
        self.projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
        self.hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? ""
        self.detail = try c.decodeIfPresent(String.self, forKey: .detail)
        self.approvalID = try c.decodeIfPresent(ApprovalID.self, forKey: .approvalID)
        self.counterpartHostID = try c.decodeIfPresent(String.self, forKey: .counterpartHostID)
        self.counterpartHostName = try c.decodeIfPresent(String.self, forKey: .counterpartHostName)
        self.at = try c.decode(Date.self, forKey: .at)
    }
}

/// One rendered feed row: a decoded `FeedEvent` plus its cast identity (the stable row id and
/// cross-connection dedup key). Shared by both renderers — the Mac bell and the iOS Home feed
/// build the same rows from the same casts.
public struct ActivityFeedItem: Identifiable, Sendable, Equatable {
    public let originHostID: String
    public let castSeq: UInt64
    public let event: FeedEvent

    public var id: String { "\(originHostID)#\(castSeq)" }

    public init(originHostID: String, castSeq: UInt64, event: FeedEvent) {
        self.originHostID = originHostID
        self.castSeq = castSeq
        self.event = event
    }

    /// Decode a feed row from an activity-channel cast; nil for any other channel/payload.
    public static func item(from cast: WireCast) -> ActivityFeedItem? {
        guard cast.channel == MeshCastChannel.activity,
              let event = FeedEvent.decode(cast) else { return nil }
        return ActivityFeedItem(
            originHostID: cast.originHostID, castSeq: cast.castSeq, event: event)
    }

    /// Fold fresh casts into a feed list: decode, drop identities already present, sort by
    /// event time (deterministic identity tiebreak), cap. The one merge both renderers use.
    public static func merged(
        _ existing: [ActivityFeedItem], adding casts: [WireCast], cap: Int = 300
    ) -> [ActivityFeedItem] {
        let held = Set(existing.map(\.id))
        let fresh = casts.compactMap(item(from:)).filter { !held.contains($0.id) }
        guard !fresh.isEmpty else { return existing }
        let all = (existing + fresh).sorted {
            if $0.event.at != $1.event.at { return $0.event.at < $1.event.at }
            return $0.id < $1.id
        }
        return all.count > cap ? Array(all.suffix(cap)) : all
    }
}

// MARK: - Mesh messaging ("messages", stream)

/// One app-level message between sessions/devices, host-mediated (`typeID` `"nucleic.msg.v1"`).
/// Addressing is exactly one of `topic` (broadcast to subscribed sessions) or `toHostID`
/// (+ optional `toSessionID`). "Directed" means *delivery filtering at the receiving host* —
/// the cast still rides the whole mesh, which is one trust domain; it is NOT confidentiality
/// between sessions.
///
/// Sender provenance (`fromSessionID`/`fromSessionTitle`/`fromHostName`) is stamped by the
/// publishing HOST from its own session record — agents can't forge it through tool arguments.
public struct MeshMessage: CastPayload, Equatable {
    public static let typeID = "nucleic.msg.v1"
    /// Publish-time cap on `body` (UTF-8 bytes) — messages are coordination, not payload
    /// transfer; big data rides the fetch verbs.
    public static let maxBodyBytes = 16 * 1024

    public let id: UUID
    /// Nil for a device/app-level sender (no originating session).
    public let fromSessionID: SessionID?
    public let fromSessionTitle: String?
    public let fromHostName: String
    /// Broadcast address: sessions subscribed to this topic receive it.
    public let topic: String?
    /// Directed address: only the host with this id delivers it (optionally to one session).
    public let toHostID: String?
    public let toSessionID: SessionID?
    /// Markdown text, ≤ `maxBodyBytes`.
    public let body: String
    public let at: Date

    public init(
        id: UUID = UUID(), fromSessionID: SessionID? = nil, fromSessionTitle: String? = nil,
        fromHostName: String, topic: String? = nil, toHostID: String? = nil,
        toSessionID: SessionID? = nil, body: String, at: Date
    ) {
        self.id = id
        self.fromSessionID = fromSessionID
        self.fromSessionTitle = fromSessionTitle
        self.fromHostName = fromHostName
        self.topic = topic
        self.toHostID = toHostID
        self.toSessionID = toSessionID
        self.body = body
        self.at = at
    }

    private enum CodingKeys: String, CodingKey {
        case id, fromSessionID, fromSessionTitle, fromHostName
        case topic, toHostID, toSessionID, body, at
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.fromSessionID = try c.decodeIfPresent(SessionID.self, forKey: .fromSessionID)
        self.fromSessionTitle = try c.decodeIfPresent(String.self, forKey: .fromSessionTitle)
        self.fromHostName = try c.decodeIfPresent(String.self, forKey: .fromHostName) ?? ""
        self.topic = try c.decodeIfPresent(String.self, forKey: .topic)
        self.toHostID = try c.decodeIfPresent(String.self, forKey: .toHostID)
        self.toSessionID = try c.decodeIfPresent(SessionID.self, forKey: .toSessionID)
        self.body = try c.decode(String.self, forKey: .body)
        self.at = try c.decode(Date.self, forKey: .at)
    }
}

// MARK: - Runner presence ("runner.presence", state, key = hostID)

/// A host's mesh-dispatch eligibility card (`typeID` `"nucleic.runner.presence.v1"`), published
/// on change (boot, project add/remove, session start/finish, settings flip) — NOT a heartbeat.
/// Liveness is the dispatcher's own live connection to the candidate; this cast carries the
/// *capability metadata* a dispatcher can't derive from a socket: capacity, backends, and which
/// projects the host holds (matched cross-host by `ProjectDescriptor` identity, the same
/// UUID/root-commit/remote matching session transfer uses).
public struct RunnerPresence: CastPayload, Equatable {
    public static let typeID = "nucleic.runner.presence.v1"

    public let hostName: String
    public let kind: PeerKind
    public let canRunAgents: Bool
    /// The user's "accept mesh-dispatched chats" toggle.
    public let acceptsMeshDispatch: Bool
    public let activeSessionCount: Int
    /// Nil = effectively unbounded (a Mac); a runner reports its pool cap.
    public let maxConcurrent: Int?
    /// Backends this host can actually launch (credentials present).
    public let backends: [BackendID]
    /// Projects this host holds, for cross-host identity matching.
    public let projects: [ProjectDescriptor]
    /// Whether this host accepts `createProject` (dispatch-time acquisition, v1.5+).
    public let canCreateProjects: Bool
    public let updatedAt: Date
    /// The host's policy bit for reproducing a project from pinned Hydrangea content, distinct
    /// from the Welcome capability of the same name.
    public let canMaterializeProjects: Bool
    /// Project key generations this host has actually read out of custody — normalized,
    /// de-duplicated, and sorted by uppercase UUID string then generation before encoding.
    public let decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey]
    /// The containers/VMs this host can run and how full they are (HYDRANGEA_RUNNER §4.1). Nil
    /// from a host that predates it, which scorers treat as "unknown", never as "empty".
    public let environmentProfile: EnvironmentProfile?
    /// Where the host's power comes from (AGENT_EVACUATION R8). Nil is unknown; `unknown` is never
    /// carried.
    public let powerSource: HydrangeaPowerSource?
    /// The coarse battery level, with hysteresis (R8). Never a percentage (R17). Nil: no battery,
    /// or unknown.
    public let batteryBucket: HydrangeaBatteryBucket?
    /// A runner, or a desktop with no battery and no lid: it does not go away on its own (R6).
    public let alwaysOn: Bool
    /// The strains the host shows (an extension of R8, 2026-10-09), sorted and unique. A strained
    /// host takes no new dispatch and is no refuge.
    public let hostStrain: [HydrangeaHostStrain]
    /// The host's location group (platform plan E-a), normalized. Nil: none declared.
    public let failureDomain: String?
    /// Set while the host's condition is only simulated by a drill (R19 I3).
    public let drill: HydrangeaDrillID?
    /// The departure notice (R8). Honoured only from the publishing host's own card.
    public let departing: HydrangeaDeparture?
    /// The sessions this host stands by for (B5 §5.1), sorted by session ID and unique. Empty —
    /// the default, and every pre-B5 host — means a standby for nothing.
    public let standbyCoverage: [HydrangeaStandbyCoverage]

    public init(
        hostName: String, kind: PeerKind, canRunAgents: Bool, acceptsMeshDispatch: Bool,
        activeSessionCount: Int, maxConcurrent: Int? = nil, backends: [BackendID],
        projects: [ProjectDescriptor], canCreateProjects: Bool = false,
        updatedAt: Date,
        canMaterializeProjects: Bool = false,
        decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey] = [],
        environmentProfile: EnvironmentProfile? = nil,
        powerSource: HydrangeaPowerSource? = nil,
        batteryBucket: HydrangeaBatteryBucket? = nil,
        alwaysOn: Bool = false,
        hostStrain: [HydrangeaHostStrain] = [],
        failureDomain: String? = nil,
        drill: HydrangeaDrillID? = nil,
        departing: HydrangeaDeparture? = nil,
        standbyCoverage: [HydrangeaStandbyCoverage] = []
    ) {
        self.hostName = hostName
        self.kind = kind
        self.canRunAgents = canRunAgents
        self.acceptsMeshDispatch = acceptsMeshDispatch
        self.activeSessionCount = activeSessionCount
        self.maxConcurrent = maxConcurrent
        self.backends = backends
        self.projects = projects
        self.canCreateProjects = canCreateProjects
        self.updatedAt = updatedAt
        self.canMaterializeProjects = canMaterializeProjects
        self.decryptableProjectKeyGenerations = decryptableProjectKeyGenerations
        self.environmentProfile = environmentProfile
        self.powerSource = powerSource?.isKnown == true ? powerSource : nil
        self.batteryBucket = batteryBucket
        self.alwaysOn = alwaysOn
        self.hostStrain = Array(Set(hostStrain)).sorted()
        self.failureDomain = HydrangeaFailureDomain.normalized(failureDomain)
        self.drill = drill
        self.departing = departing
        self.standbyCoverage = HydrangeaStandbyCoverage.normalized(standbyCoverage)
    }

    private enum CodingKeys: String, CodingKey {
        case hostName, kind, canRunAgents, acceptsMeshDispatch, activeSessionCount
        case maxConcurrent, backends, projects, canCreateProjects, updatedAt
        case canMaterializeProjects, decryptableProjectKeyGenerations
        case environmentProfile
        case powerSource, batteryBucket, alwaysOn, hostStrain, failureDomain, drill, departing
        case standbyCoverage
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? ""
        self.kind = try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? .mac
        self.canRunAgents = try c.decodeIfPresent(Bool.self, forKey: .canRunAgents) ?? false
        self.acceptsMeshDispatch =
            try c.decodeIfPresent(Bool.self, forKey: .acceptsMeshDispatch) ?? false
        self.activeSessionCount =
            try c.decodeIfPresent(Int.self, forKey: .activeSessionCount) ?? 0
        self.maxConcurrent = try c.decodeIfPresent(Int.self, forKey: .maxConcurrent)
        // Lenient: a future backend id this build doesn't know is skipped, not fatal — the rest
        // of the presence card (and its other backends) stays usable.
        let backendRaws = try c.decodeIfPresent([String].self, forKey: .backends) ?? []
        self.backends = backendRaws.compactMap(BackendID.init(rawValue:))
        self.projects = try c.decodeIfPresent([ProjectDescriptor].self, forKey: .projects) ?? []
        self.canCreateProjects =
            try c.decodeIfPresent(Bool.self, forKey: .canCreateProjects) ?? false
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        self.canMaterializeProjects =
            try c.decodeIfPresent(Bool.self, forKey: .canMaterializeProjects) ?? false
        self.decryptableProjectKeyGenerations = try c.decodeIfPresent(
            [HydrangeaDecryptableProjectKey].self,
            forKey: .decryptableProjectKeyGenerations) ?? []
        // Lenient: a profile this build cannot read costs only the profile, never the card.
        self.environmentProfile =
            (try? c.decodeIfPresent(EnvironmentProfile.self, forKey: .environmentProfile)) ?? nil
        // The evacuation fields (R8, E-a) are just as lenient: a malformed value costs only that
        // field, and a raw-string value from a newer build decodes as itself.
        let power = (try? c.decodeIfPresent(HydrangeaPowerSource.self, forKey: .powerSource)) ?? nil
        self.powerSource = power?.isKnown == true ? power : nil
        self.batteryBucket =
            (try? c.decodeIfPresent(HydrangeaBatteryBucket.self, forKey: .batteryBucket)) ?? nil
        self.alwaysOn = (try? c.decodeIfPresent(Bool.self, forKey: .alwaysOn)) ?? false
        let strain =
            (try? c.decodeIfPresent([HydrangeaHostStrain].self, forKey: .hostStrain)) ?? nil
        self.hostStrain = Array(Set(strain ?? [])).sorted()
        self.failureDomain = HydrangeaFailureDomain.normalized(
            (try? c.decodeIfPresent(String.self, forKey: .failureDomain)) ?? nil)
        self.drill = (try? c.decodeIfPresent(HydrangeaDrillID.self, forKey: .drill)) ?? nil
        self.departing =
            (try? c.decodeIfPresent(HydrangeaDeparture.self, forKey: .departing)) ?? nil
        // Lenient per entry (B5 §5.1): a malformed entry is dropped alone, never the card.
        self.standbyCoverage = ((try? c.decodeIfPresent(
            HydrangeaLenientStandbyCoverageList.self, forKey: .standbyCoverage)) ?? nil)?
            .entries ?? []
    }

    /// Writes every legacy field in the order and with the optionality the synthesized encoder
    /// used, then each later addition only when it is non-default — so a presence card from a host
    /// that cannot materialize and publishes no environment profile is byte-identical to its
    /// pre-slice-3 encoding. The evacuation fields follow the same rule, so a card from a host
    /// with no condition source is byte-identical to its pre-B1 encoding.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hostName, forKey: .hostName)
        try c.encode(kind, forKey: .kind)
        try c.encode(canRunAgents, forKey: .canRunAgents)
        try c.encode(acceptsMeshDispatch, forKey: .acceptsMeshDispatch)
        try c.encode(activeSessionCount, forKey: .activeSessionCount)
        try c.encodeIfPresent(maxConcurrent, forKey: .maxConcurrent)
        try c.encode(backends, forKey: .backends)
        try c.encode(projects, forKey: .projects)
        try c.encode(canCreateProjects, forKey: .canCreateProjects)
        try c.encode(updatedAt, forKey: .updatedAt)
        if canMaterializeProjects {
            try c.encode(true, forKey: .canMaterializeProjects)
        }
        if !decryptableProjectKeyGenerations.isEmpty {
            try c.encode(
                decryptableProjectKeyGenerations, forKey: .decryptableProjectKeyGenerations)
        }
        try c.encodeIfPresent(environmentProfile, forKey: .environmentProfile)
        try c.encodeIfPresent(powerSource, forKey: .powerSource)
        try c.encodeIfPresent(batteryBucket, forKey: .batteryBucket)
        if alwaysOn { try c.encode(true, forKey: .alwaysOn) }
        if !hostStrain.isEmpty { try c.encode(hostStrain, forKey: .hostStrain) }
        try c.encodeIfPresent(failureDomain, forKey: .failureDomain)
        try c.encodeIfPresent(drill, forKey: .drill)
        try c.encodeIfPresent(departing, forKey: .departing)
        if !standbyCoverage.isEmpty { try c.encode(standbyCoverage, forKey: .standbyCoverage) }
    }

    /// This card with `standbyCoverage` replaced, every other field unchanged. The node applies it
    /// last, after the evacuation overlay, so no other overlay can drop it.
    public func withStandbyCoverage(_ coverage: [HydrangeaStandbyCoverage]) -> RunnerPresence {
        RunnerPresence(
            hostName: hostName, kind: kind, canRunAgents: canRunAgents,
            acceptsMeshDispatch: acceptsMeshDispatch, activeSessionCount: activeSessionCount,
            maxConcurrent: maxConcurrent, backends: backends, projects: projects,
            canCreateProjects: canCreateProjects, updatedAt: updatedAt,
            canMaterializeProjects: canMaterializeProjects,
            decryptableProjectKeyGenerations: decryptableProjectKeyGenerations,
            environmentProfile: environmentProfile, powerSource: powerSource,
            batteryBucket: batteryBucket, alwaysOn: alwaysOn, hostStrain: hostStrain,
            failureDomain: failureDomain, drill: drill, departing: departing,
            standbyCoverage: coverage)
    }
}

// MARK: - Environment profile (HYDRANGEA_RUNNER §4.1)

/// What kind of guest an environment is. It names the guest, never the engine that serves it
/// (Apple containerization or Virtualization.framework on a Mac, KVM on a hydrangeaOS box, Hyper-V
/// or WSL on Windows): a borrower asks for a class and does not care how a member provides it.
public enum EnvironmentClass: String, Sendable, Codable, CaseIterable, Comparable {
    case linuxContainer
    case linuxVM
    case macVM
    case windowsVM
    case android

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One environment class a host can run, and how full it is right now.
public struct EnvironmentClassCapacity: Sendable, Codable, Equatable {
    public let environmentClass: EnvironmentClass
    /// Architectures this host runs the class at native speed, e.g. `arm64`.
    public let nativeArches: [String]
    /// Architectures it can only emulate. Empty when it cannot emulate any.
    public let emulatedArches: [String]
    /// How many can run at once. Nil means there is no fixed count (containers on a Mac): the
    /// host's ``HostPressure`` is the limit then.
    public let capacity: Int?
    /// Running or booting now.
    public let inUse: Int
    /// Callers waiting for a slot. Waiting is demand the host could not meet, so it counts toward
    /// the class's load as much as a running guest does.
    public let queued: Int
    /// Whether this host lends the class to other members as a cross-host workspace lease
    /// (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §3.3): the grantor's per-class serving opt-in.
    /// `inUse` and `queued` already count leased-out guests. Encoded only when true.
    public let leasable: Bool

    public init(
        environmentClass: EnvironmentClass, nativeArches: [String], emulatedArches: [String] = [],
        capacity: Int?, inUse: Int, queued: Int = 0, leasable: Bool = false
    ) {
        self.environmentClass = environmentClass
        self.nativeArches = nativeArches
        self.emulatedArches = emulatedArches
        self.capacity = capacity
        self.inUse = inUse
        self.queued = queued
        self.leasable = leasable
    }

    /// Slots free now, or nil when the class has no fixed count.
    public var freeSlots: Int? {
        capacity.map { max($0 - inUse - queued, 0) }
    }

    /// Occupied share of the class, with waiting callers counted as occupying it: 1 or more means
    /// a new caller would wait. Nil when the class has no fixed count.
    public var loadRatio: Double? {
        guard let capacity else { return nil }
        guard capacity > 0 else { return 1 }
        return Double(inUse + queued) / Double(capacity)
    }

    private enum CodingKeys: String, CodingKey {
        case environmentClass = "class"
        case nativeArches, emulatedArches, capacity, inUse, queued
        case leasable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.environmentClass = try c.decode(EnvironmentClass.self, forKey: .environmentClass)
        self.nativeArches = try c.decodeIfPresent([String].self, forKey: .nativeArches) ?? []
        self.emulatedArches = try c.decodeIfPresent([String].self, forKey: .emulatedArches) ?? []
        self.capacity = try c.decodeIfPresent(Int.self, forKey: .capacity)
        self.inUse = try c.decodeIfPresent(Int.self, forKey: .inUse) ?? 0
        self.queued = try c.decodeIfPresent(Int.self, forKey: .queued) ?? 0
        self.leasable = try c.decodeIfPresent(Bool.self, forKey: .leasable) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(environmentClass, forKey: .environmentClass)
        try c.encode(nativeArches, forKey: .nativeArches)
        if !emulatedArches.isEmpty { try c.encode(emulatedArches, forKey: .emulatedArches) }
        try c.encodeIfPresent(capacity, forKey: .capacity)
        try c.encode(inUse, forKey: .inUse)
        if queued != 0 { try c.encode(queued, forKey: .queued) }
        if leasable { try c.encode(true, forKey: .leasable) }
    }
}

/// How hard a host is working, in coarse buckets. Presence goes to every paired device, so it
/// carries buckets rather than exact figures, the same rule AGENT_EVACUATION R17 applies to
/// battery level.
public struct HostPressure: Sendable, Codable, Equatable {
    public enum Level: String, Sendable, Codable, Comparable, CaseIterable {
        case low
        case moderate
        case high
        case critical

        private var rank: Int {
            switch self {
            case .low: 0
            case .moderate: 1
            case .high: 2
            case .critical: 3
            }
        }

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

        /// The load figure a scorer reads for this level, on the same 0...1 scale as a session or
        /// class ratio. `high` sits under 1 so a high-pressure host still beats a full one.
        public var loadEquivalent: Double {
            switch self {
            case .low: 0
            case .moderate: 0.5
            case .high: 0.85
            case .critical: 1
            }
        }
    }

    public let cpuCores: Int?
    public let memory: Level?
    public let cpu: Level?

    public init(cpuCores: Int? = nil, memory: Level? = nil, cpu: Level? = nil) {
        self.cpuCores = cpuCores
        self.memory = memory
        self.cpu = cpu
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores)
        // A level this build does not know reads as unknown rather than failing the profile.
        self.memory = (try? c.decodeIfPresent(Level.self, forKey: .memory)) ?? nil
        self.cpu = (try? c.decodeIfPresent(Level.self, forKey: .cpu)) ?? nil
    }

    private enum CodingKeys: String, CodingKey { case cpuCores, memory, cpu }
}

/// The containers/VMs a host can run and how busy it is, carried on its ``RunnerPresence``.
public struct EnvironmentProfile: Sendable, Codable, Equatable {
    /// One entry per class the host serves, sorted by class. A class that is absent is one the
    /// host cannot run at all.
    public let classes: [EnvironmentClassCapacity]
    public let hostPressure: HostPressure?

    public init(classes: [EnvironmentClassCapacity], hostPressure: HostPressure? = nil) {
        self.classes = classes.sorted { $0.environmentClass < $1.environmentClass }
        self.hostPressure = hostPressure
    }

    public func capacity(for environmentClass: EnvironmentClass) -> EnvironmentClassCapacity? {
        classes.first { $0.environmentClass == environmentClass }
    }

    private enum CodingKeys: String, CodingKey { case classes, hostPressure }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Skip entries this build cannot read (a class added later) instead of losing the rest.
        var entries = try c.nestedUnkeyedContainer(forKey: .classes)
        var classes: [EnvironmentClassCapacity] = []
        while !entries.isAtEnd {
            if let entry = try? entries.decode(EnvironmentClassCapacity.self) {
                classes.append(entry)
            } else {
                _ = try entries.decode(SkippedEntry.self)
            }
        }
        self.init(
            classes: classes,
            hostPressure: (try? c.decodeIfPresent(HostPressure.self, forKey: .hostPressure)) ?? nil)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(classes, forKey: .classes)
        try c.encodeIfPresent(hostPressure, forKey: .hostPressure)
    }

    /// Consumes one array element of any shape, so decoding can move past an unreadable entry.
    private struct SkippedEntry: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

// MARK: - Live composer typing ("composer.typing", state, key = sessionID)

/// A session's shared composer draft (`typeID` `"nucleic.composer.typing.v1"`) — the text every
/// device's composer for that session holds, and whether a device is editing it right now.
///
/// The draft is *one* piece of mesh state, not a per-device one (hence key = sessionID): any
/// device may edit it, and while one does (`editing`, published throttled per keystroke) every
/// other composer locks and renders the incoming `text` above the field. When the editor stops —
/// idle, or it closed the chat — the entry is republished with `editing: false`: the same text
/// then *settles into* every device's composer field and they unlock, so whoever picks it up next
/// continues from where the last device left off. Only consuming the draft (sending it) or
/// emptying the field tombstones the key, clearing the text mesh-wide.
///
/// The publishing HOST stamps `deviceID`/`deviceName`: a Mac editor publishes as itself; a
/// phone's typing rides `ClientMsg.composerTyping` and the session's host republishes it on the
/// phone's behalf (casts are HostMsg-only), stamping the authenticated connection's identity —
/// a client can't forge who is typing.
///
/// Liveness is dual-guarded: the editor's side settles after `idleTimeout` without keystrokes,
/// and every watcher *also* settles an entry locally `staleTimeout` after `at` — so an editor
/// that vanishes mid-word (crash, dropped socket) can never leave composers locked mesh-wide,
/// and what it had streamed is still kept.
public struct ComposerTypingState: CastPayload, Equatable {
    public static let typeID = "nucleic.composer.typing.v1"

    /// Editing ends after this long without a keystroke: the editor's device (or the host
    /// relaying a phone) republishes the entry settled, which unlocks every watcher and moves
    /// the text into its composer.
    public static let idleTimeout: TimeInterval = 5
    /// Watcher-side settle for an entry whose editor never published one: `idleTimeout` plus
    /// slack for one publish interval and transit, so a healthy editor always settles first.
    public static let staleTimeout: TimeInterval = idleTimeout + 3
    /// Publish-time throttle: at most one cast per interval while typing (trailing edge kept,
    /// so watchers always converge on the final text).
    public static let minPublishInterval: TimeInterval = 0.25
    /// Publish-time cap on the shared draft — a composer line, not a transfer. Truncated,
    /// never dropped, so a long draft still locks watchers.
    public static let maxTextChars = 2000

    public let sessionID: SessionID
    /// The device that last touched the draft (its hostID / paired deviceID) — watchers compare
    /// against their own identity so an editor never locks (or re-adopts from) itself.
    public let deviceID: String
    /// That device's friendly name at publish time ("Blake's iPhone", "Studio").
    public let deviceName: String
    /// The shared draft, truncated to `maxTextChars`.
    public let text: String
    public let at: Date
    /// True while `deviceID` is actively editing: other composers lock and render `text` above
    /// their field. False once it stops — `text` is then the session's settled draft, which
    /// every device moves into its own composer and unlocks. Defaults to true when decoding a
    /// peer that predates settling: it only ever published entries while typing.
    public let editing: Bool

    public init(
        sessionID: SessionID, deviceID: String, deviceName: String, text: String, at: Date,
        editing: Bool = true
    ) {
        self.sessionID = sessionID
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.text = String(text.prefix(Self.maxTextChars))
        self.at = at
        self.editing = editing
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID, deviceID, deviceName, text, at, editing
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        self.deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID) ?? ""
        self.deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.at = try c.decodeIfPresent(Date.self, forKey: .at) ?? .distantPast
        self.editing = try c.decodeIfPresent(Bool.self, forKey: .editing) ?? true
    }

    /// Whether an `editing` entry is still recent enough to lock watchers at `now` (the
    /// watcher-side crash guard; a settled entry never locks, however old).
    public func isFresh(at now: Date) -> Bool {
        now.timeIntervalSince(at) < Self.staleTimeout
    }

    /// Whether this entry locks other devices' composers at `now`.
    public func locksComposers(at now: Date) -> Bool { editing && isFresh(at: now) }

    /// This entry with its editing claim dropped — the shared text stands, nobody holds it.
    /// Published by the editor when it goes idle, and applied locally by a watcher whose editor
    /// went silent (`staleTimeout`) so its text is kept rather than lost.
    public func settled() -> ComposerTypingState {
        editing
            ? ComposerTypingState(
                sessionID: sessionID, deviceID: deviceID, deviceName: deviceName, text: text,
                at: at, editing: false)
            : self
    }
}

/// The client→host report riding `ClientMsg.composerTyping`: what this device's composer for
/// `sessionID` holds right now, and whether it is still editing it. The host stamps the sender's
/// identity from the authenticated connection — the struct deliberately carries none.
///
/// `active: false` ends this device's editing claim, and `text` says what to do with the draft:
/// non-empty settles it (the host republishes the entry settled, so every composer keeps that
/// text and unlocks), empty clears it mesh-wide (sent, or the field was emptied — the host
/// tombstones the key). An older client only ever sends `active: false` with empty text, which
/// clears exactly as it always did.
public struct WireComposerTyping: Sendable, Codable, Equatable {
    public let sessionID: SessionID
    /// The draft so far. With `active: false` it is the text to settle — empty means clear.
    public let text: String
    /// True while typing continues; false ends this device's editing claim (settle or clear).
    public let active: Bool

    public init(sessionID: SessionID, text: String, active: Bool) {
        self.sessionID = sessionID
        self.text = text
        self.active = active
    }

    private enum CodingKeys: String, CodingKey { case sessionID, text, active }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
    }
}

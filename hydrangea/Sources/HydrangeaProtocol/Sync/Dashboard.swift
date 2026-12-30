import Foundation

/// The host-state projection behind the phone's Home / Projects / To-Dos surfaces — the
/// mobile mirror of the Mac dashboard (UX_MACOS §2). Pushed on connect and whenever it
/// changes (`HostMsg.dashboard`). Read-friendly value types; the phone acts on them via the
/// control `ClientMsg`s.

public struct DashboardCounts: Sendable, Codable, Equatable {
    public let projects: Int
    public let chats: Int
    public let activeChats: Int
    public let messages: Int
    public let activeDays: Int
    /// Total tokens used across every session (mirrors `DashboardStats.tokens`).
    public let tokens: Int

    public init(
        projects: Int, chats: Int, activeChats: Int, messages: Int, activeDays: Int, tokens: Int = 0
    ) {
        self.projects = projects
        self.chats = chats
        self.activeChats = activeChats
        self.messages = messages
        self.activeDays = activeDays
        self.tokens = tokens
    }
    public static let empty = DashboardCounts(
        projects: 0, chats: 0, activeChats: 0, messages: 0, activeDays: 0, tokens: 0)

    private enum CodingKeys: String, CodingKey {
        case projects, chats, activeChats, messages, activeDays, tokens
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.projects = try c.decode(Int.self, forKey: .projects)
        self.chats = try c.decode(Int.self, forKey: .chats)
        self.activeChats = try c.decode(Int.self, forKey: .activeChats)
        self.messages = try c.decode(Int.self, forKey: .messages)
        self.activeDays = try c.decode(Int.self, forKey: .activeDays)
        // Tolerate a host that predates token tracking — its dashboards report no token total.
        self.tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
    }
}

/// One day's activity for the grid: its message count and tokens used. (An array of these, not a
/// `[Date:Int]` map, since CBOR map keys are strings — keeps the wire shape clean and ordered.)
public struct ActivityDay: Sendable, Codable, Equatable {
    public let day: Date     // start-of-day
    public let count: Int    // user messages
    public let tokens: Int   // tokens used that day (0 when none recorded — grid falls back to count)
    public init(day: Date, count: Int, tokens: Int = 0) {
        self.day = day
        self.count = count
        self.tokens = tokens
    }

    private enum CodingKeys: String, CodingKey { case day, count, tokens }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.day = try c.decode(Date.self, forKey: .day)
        self.count = try c.decode(Int.self, forKey: .count)
        // Tolerate days from a host that predates token tracking — they shade by message count.
        self.tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
    }
}

public struct WireProject: Sendable, Codable, Equatable, Identifiable {
    public let id: ProjectID
    public let name: String
    public let defaultBranch: String
    public let sessionCount: Int
    public let activeCount: Int
    /// Whether the project is under Nucleic Control. Gates control-only capabilities on the
    /// remote — notably Orchestra, which a non-Control project's sessions may not use.
    public let isNucleicControlled: Bool
    /// Whether the project runs on nvrsion rather than git worktrees. A remote surface's composer
    /// needs it for the same reason the owner's does: nvrsion projects have no branch to pick and
    /// no worktree to choose, so the controls are replaced rather than shown inert.
    public let nvrsionActive: Bool
    /// Whether the project's sessions run in a sandbox container (the shield badge). Describes the
    /// *owner's* runtime, which is exactly what a chat started here would run in.
    public let sandboxed: Bool
    /// The project's local branch names, so a remote surface's composer can offer the same
    /// base-branch picker the owner's does. Capped by the publisher — this is a menu, not a branch
    /// browser — and empty from a host that predates the field, which simply leaves the picker
    /// showing the default branch alone.
    public let branches: [String]
    /// Filesystem root on the owning host. Nil for a project kind with no filesystem root.
    public let rootPath: String?
    /// Schema-blind, reverse-DNS-namespaced application projection data.
    public let appFacets: [String: JSONValue]?
    /// T4: the project's repo identity (`SharedProjectIdentity.key`). Set only in a guest's dashboard, from the host's
    /// `guestProjectKeys()`, so a guest can narrow by the keys its grant and its connectors name. Encoded only when set.
    public let repoKey: String?

    public init(
        id: ProjectID, name: String, defaultBranch: String, sessionCount: Int, activeCount: Int,
        isNucleicControlled: Bool = false, nvrsionActive: Bool = false, sandboxed: Bool = false,
        branches: [String] = [], rootPath: String? = nil,
        appFacets: [String: JSONValue]? = nil,
        repoKey: String? = nil
    ) {
        self.id = id
        self.name = name
        self.defaultBranch = defaultBranch
        self.sessionCount = sessionCount
        self.activeCount = activeCount
        self.isNucleicControlled = isNucleicControlled
        self.nvrsionActive = nvrsionActive
        self.sandboxed = sandboxed
        self.branches = branches
        self.rootPath = rootPath
        self.appFacets = appFacets
        self.repoKey = repoKey
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, defaultBranch, sessionCount, activeCount, isNucleicControlled
        case nvrsionActive, sandboxed, branches, rootPath, appFacets
        case repoKey
    }

    // `encode(to:)` is synthesized: an optional field is written with `encodeIfPresent`, so a nil `repoKey` writes no key
    // and every other field is written exactly as before (`WireProjectRepoKeyCodingTests` pins it).

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(ProjectID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.defaultBranch = try c.decode(String.self, forKey: .defaultBranch)
        self.sessionCount = try c.decode(Int.self, forKey: .sessionCount)
        self.activeCount = try c.decode(Int.self, forKey: .activeCount)
        // Tolerate dashboards from a host that predates the field — they default to "not controlled".
        self.isNucleicControlled =
            try c.decodeIfPresent(Bool.self, forKey: .isNucleicControlled) ?? false
        // Likewise for the two composer-shaping flags: an older host's projects read as plain
        // git-worktree, unsandboxed projects, which is what its composer showed anyway.
        self.nvrsionActive = try c.decodeIfPresent(Bool.self, forKey: .nvrsionActive) ?? false
        self.sandboxed = try c.decodeIfPresent(Bool.self, forKey: .sandboxed) ?? false
        self.branches = try c.decodeIfPresent([String].self, forKey: .branches) ?? []
        self.rootPath = try c.decodeIfPresent(String.self, forKey: .rootPath)
        self.appFacets = try c.decodeIfPresent([String: JSONValue].self, forKey: .appFacets)
        self.repoKey = try c.decodeIfPresent(String.self, forKey: .repoKey)
    }
}

public struct WireTodo: Sendable, Codable, Equatable, Identifiable {
    public let id: TodoID
    public let text: String
    public let summary: String?
    public let projectID: ProjectID?
    public let projectName: String?
    public let status: TodoStatus
    public let dispatchedSessionID: SessionID?
    /// AI-triage level as its raw name ("critical"/"high"/"medium"/"low"), nil when
    /// untriaged or from a host that predates the field. A string (not an enum) so a
    /// future level doesn't break older phones — unknown values render as no badge.
    public let triage: String?
    public let updatedAt: Date

    public init(
        id: TodoID, text: String, summary: String?, projectID: ProjectID?, projectName: String?,
        status: TodoStatus, dispatchedSessionID: SessionID?, triage: String? = nil, updatedAt: Date
    ) {
        self.id = id
        self.text = text
        self.summary = summary
        self.projectID = projectID
        self.projectName = projectName
        self.status = status
        self.dispatchedSessionID = dispatchedSessionID
        self.triage = triage
        self.updatedAt = updatedAt
    }
}

public struct DashboardSnapshot: Sendable, Codable, Equatable {
    public let counts: DashboardCounts
    public let activity: [ActivityDay]
    public let projects: [WireProject]
    public let todos: [WireTodo]
    /// Account-wide subscription usage for the phone's quota gauges (nil when the host
    /// can't fetch it — logged out, API-key auth, or a host that predates the field).
    public let usage: WireSubscriptionUsage?
    /// Codex (ChatGPT-subscription) usage for the phone's Codex quota gauge — the weekly window
    /// the host's `AppStore.codexUsage` holds. `CodexUsage` is already wire-safe, so it rides
    /// directly (no separate projection). Nil until a Codex backend reports one, or from a
    /// host that predates the field.
    public let codexUsage: CodexUsage?
    /// Grok (xAI-subscription) credit usage for the phone's Grok quota gauge — the billing
    /// period's included allowance the host's `AppStore.grokUsage` holds. `GrokUsage` is
    /// already wire-safe, so it rides directly. Nil until the host's poll finds a grok login,
    /// or from a host that predates the field.
    public let grokUsage: GrokUsage?
    /// Provider status feeds for the phone's status pill (empty before the host's first
    /// poll, or from a host that predates the field).
    public let statusFeeds: [WireStatusFeed]

    public init(
        counts: DashboardCounts, activity: [ActivityDay], projects: [WireProject],
        todos: [WireTodo], usage: WireSubscriptionUsage? = nil, codexUsage: CodexUsage? = nil,
        grokUsage: GrokUsage? = nil, statusFeeds: [WireStatusFeed] = []
    ) {
        self.counts = counts
        self.activity = activity
        self.projects = projects
        self.todos = todos
        self.usage = usage
        self.codexUsage = codexUsage
        self.grokUsage = grokUsage
        self.statusFeeds = statusFeeds
    }
    public static let empty = DashboardSnapshot(counts: .empty, activity: [], projects: [], todos: [])

    private enum CodingKeys: String, CodingKey {
        case counts, activity, projects, todos, usage, codexUsage, grokUsage, statusFeeds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.counts = try c.decode(DashboardCounts.self, forKey: .counts)
        self.activity = try c.decode([ActivityDay].self, forKey: .activity)
        self.projects = try c.decode([WireProject].self, forKey: .projects)
        self.todos = try c.decode([WireTodo].self, forKey: .todos)
        // Tolerate dashboards from a host that predates usage/status projection.
        self.usage = try c.decodeIfPresent(WireSubscriptionUsage.self, forKey: .usage)
        self.codexUsage = try c.decodeIfPresent(CodexUsage.self, forKey: .codexUsage)
        self.grokUsage = try c.decodeIfPresent(GrokUsage.self, forKey: .grokUsage)
        self.statusFeeds = try c.decodeIfPresent([WireStatusFeed].self, forKey: .statusFeeds) ?? []
    }
}

// MARK: - Control request payloads (control scope)

/// Start a new chat in a project (the Mac's home composer, mirrored — UX_MACOS §2).
public struct StartChatRequest: Sendable, Codable, Equatable {
    public let projectID: ProjectID
    public let message: String
    public let model: String?
    public let effort: String?
    public let baseBranch: String?
    public let useWorktree: Bool
    public let auto: Bool?
    /// Files/images attached to the opening message, carried as bytes for the host to materialize
    /// into the new session's working tree (see `AttachmentMaterializer`). Empty for a plain chat.
    public let attachments: [WireAttachment]
    /// Start-request correlation id: the host answers with `HostMsg.chatStarted` carrying the same
    /// id, so the requester can render the outcome. The *verb* says what kind of start this is —
    /// `ClientMsg.startChat` is mesh dispatch (a host advertising
    /// `WireCapabilities.canAcknowledgeDispatch` treats a REPEATED id as the same dispatch: ack the
    /// existing session, start nothing, which is what makes timeout-retry safe), while
    /// `ClientMsg.startChatDirect` is a remote surface's own composer (gated on
    /// `canStartChatDirect`, deliberately not idempotent). Required on both verbs in the v2 wire
    /// dialect, and on `startChatDirect` in every dialect (SDK design §7.2(a)); optional in the
    /// type only so a v1 peer's id-less `startChat` still decodes — that is the legacy shared arm,
    /// which starts the chat and reports nothing back.
    public let requestID: String?
    /// Hydrangea: the device this chat was dispatched FROM when the user chose
    /// the "Hydrangea" run target. Non-nil ⇒ the session is *Hydrangea-managed*: the owning host keeps
    /// it on the optimal mesh host between turns (rebalancing via session transfer), and neither
    /// dispatch nor rebalancing may ever place it on this device — "Hydrangea" means "anywhere on
    /// the mesh but here". Optional/additive: an older host ignores it and simply runs the chat
    /// unmanaged.
    public let hydrangeaOriginDeviceID: String?
    /// A direct start may ask the project owner to place the chat back on the authenticated
    /// requesting Mac. This is the remote-project composer's explicit “Here” destination, distinct
    /// from both running on the owner and Hydrangea's managed auto-placement. The owner resolves or
    /// clones the repository on the requester before forwarding the start there.
    ///
    /// Capability-gated by `WireCapabilities.canStartChatOnRequestingDevice`; an older owner must
    /// never be sent `true`, because it would ignore the additive field and start on itself.
    public let startOnRequestingDevice: Bool
    /// The Intelligence rail's stop (`IntelligenceLevel.rawValue`) the remote composer was set to.
    /// Current clients also send the concrete `model`/`effort` from the host-projected route they
    /// displayed: the explicit pair is launch authority, while this value preserves the rail's
    /// position and routing provenance. Older clients may leave the pair nil and ask the host to
    /// resolve the stop. Orchestra rides the existing `effort` sentinel (with `intelligence` at
    /// Max), so it needs no field of its own. Optional/additive: a host that predates the field
    /// ignores it and starts the chat on its defaults.
    public let intelligence: Int?
    /// The purpose (`PromptPurpose.rawValue`) the requester's classifier assigned to the prompt
    /// when it resolved `model`/`effort` at `intelligence`. The host records it as the session's
    /// routed purpose instead of re-classifying, so the chat's rail routes every later stop on the
    /// same purpose the sending composer displayed. `nil` ⇒ the host classifies the prompt itself,
    /// which is what an older client (or a manual pick with no routing) gets.
    public let purpose: String?
    /// Whether the new chat should ship its branch on completion (the composer's Merge toggle).
    /// `nil` ⇒ the host's own default for the project, which is what an older client got.
    public let ship: Bool?
    /// The composer's worktree *mode* ("always"/"auto"/"never"), distinct from the resolved
    /// `useWorktree` verdict: a remote surface resolves "auto" against its own classifier but
    /// cannot see whether the owner's main checkout is busy, so it sends the mode too and lets
    /// the owner re-decide with that half in hand. `nil` ⇒ take `useWorktree` at face value.
    public let worktreeMode: String?
    /// The dispatching device's "SSH over cloudflared" setting for this project
    /// (``ProjectSandbox/sshOverCloudflared``, see `CloudflaredSSH`). The toggle describes whether
    /// the project's `origin` host is only reachable through a Cloudflare tunnel — a fact about the
    /// user's infrastructure, not about one Mac — so the origin device is authoritative for it and
    /// states it here; the accepting host adopts it onto its own copy of the project before
    /// starting the session, so the sandbox it builds gets the same `ProxyCommand` stanza.
    ///
    /// `nil` ⇒ the sender says nothing (a peer that predates the field, or a phone's
    /// `startChatDirect`, which has no such setting) and the accepting host keeps its own value —
    /// the behaviour every client had before this field existed.
    public let sshOverCloudflared: Bool?
    /// Start the chat in the provider's fast mode (served faster at a higher price). `nil` says nothing
    /// and starts at standard speed, which is also what a host that predates the field does.
    public let fastMode: Bool?
    /// Exact origin checkout to use for an applied-holder/materialized start.
    public let materializedCheckout: HydrangeaMaterializationPin?

    public init(
        projectID: ProjectID, message: String, model: String? = nil, effort: String? = nil,
        baseBranch: String? = nil, useWorktree: Bool = true, auto: Bool? = nil,
        attachments: [WireAttachment] = [], requestID: String? = nil,
        hydrangeaOriginDeviceID: String? = nil, intelligence: Int? = nil,
        ship: Bool? = nil, worktreeMode: String? = nil, sshOverCloudflared: Bool? = nil,
        startOnRequestingDevice: Bool = false,
        materializedCheckout: HydrangeaMaterializationPin? = nil,
        purpose: String? = nil, fastMode: Bool? = nil
    ) {
        self.projectID = projectID
        self.message = message
        self.model = model
        self.effort = effort
        self.baseBranch = baseBranch
        self.useWorktree = useWorktree
        self.auto = auto
        self.attachments = attachments
        self.requestID = requestID
        self.hydrangeaOriginDeviceID = hydrangeaOriginDeviceID
        self.startOnRequestingDevice = startOnRequestingDevice
        self.intelligence = intelligence
        self.purpose = purpose
        self.ship = ship
        self.worktreeMode = worktreeMode
        self.sshOverCloudflared = sshOverCloudflared
        self.materializedCheckout = materializedCheckout
        self.fastMode = fastMode
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, message, model, effort, baseBranch, useWorktree, auto, attachments
        case requestID, intelligence, purpose, ship, worktreeMode, sshOverCloudflared
        case startOnRequestingDevice, materializedCheckout, fastMode
        // Pinned to its pre-Hydrangea spelling — the wire key predates the rename.
        case hydrangeaOriginDeviceID = "covalenceOriginDeviceID"
        // Older wire key still emitted by peers from two renames ago. Decoded as a fallback and
        // dual-emitted during the transition so a mixed-version mesh interops.
        case legacyHydrangeaOriginDeviceID = "carbonOriginDeviceID"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectID = try c.decode(ProjectID.self, forKey: .projectID)
        message = try c.decode(String.self, forKey: .message)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        baseBranch = try c.decodeIfPresent(String.self, forKey: .baseBranch)
        useWorktree = try c.decode(Bool.self, forKey: .useWorktree)
        auto = try c.decodeIfPresent(Bool.self, forKey: .auto)
        // Older senders omit `attachments` — default to none rather than failing to decode.
        attachments = try c.decodeIfPresent([WireAttachment].self, forKey: .attachments) ?? []
        requestID = try c.decodeIfPresent(String.self, forKey: .requestID)
        hydrangeaOriginDeviceID = try c.decodeIfPresent(String.self, forKey: .hydrangeaOriginDeviceID)
            ?? c.decodeIfPresent(String.self, forKey: .legacyHydrangeaOriginDeviceID)
        startOnRequestingDevice =
            try c.decodeIfPresent(Bool.self, forKey: .startOnRequestingDevice) ?? false
        intelligence = try c.decodeIfPresent(Int.self, forKey: .intelligence)
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose)
        ship = try c.decodeIfPresent(Bool.self, forKey: .ship)
        worktreeMode = try c.decodeIfPresent(String.self, forKey: .worktreeMode)
        // Absent stays `nil` — distinct from `false`, which is the origin device telling this host
        // to turn the tunnel off.
        sshOverCloudflared = try c.decodeIfPresent(Bool.self, forKey: .sshOverCloudflared)
        materializedCheckout = try c.decodeIfPresent(
            HydrangeaMaterializationPin.self, forKey: .materializedCheckout)
        fastMode = try c.decodeIfPresent(Bool.self, forKey: .fastMode)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(projectID, forKey: .projectID)
        try c.encode(message, forKey: .message)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(effort, forKey: .effort)
        try c.encodeIfPresent(baseBranch, forKey: .baseBranch)
        try c.encode(useWorktree, forKey: .useWorktree)
        try c.encodeIfPresent(auto, forKey: .auto)
        // Only emit the key when there's something to send, so a plain chat stays byte-identical
        // to the pre-attachment wire form.
        if !attachments.isEmpty { try c.encode(attachments, forKey: .attachments) }
        try c.encodeIfPresent(requestID, forKey: .requestID)
        try c.encodeIfPresent(hydrangeaOriginDeviceID, forKey: .hydrangeaOriginDeviceID)
        if startOnRequestingDevice {
            try c.encode(true, forKey: .startOnRequestingDevice)
        }
        try c.encodeIfPresent(intelligence, forKey: .intelligence)
        try c.encodeIfPresent(purpose, forKey: .purpose)
        try c.encodeIfPresent(ship, forKey: .ship)
        try c.encodeIfPresent(worktreeMode, forKey: .worktreeMode)
        try c.encodeIfPresent(sshOverCloudflared, forKey: .sshOverCloudflared)
        try c.encodeIfPresent(materializedCheckout, forKey: .materializedCheckout)
        try c.encodeIfPresent(fastMode, forKey: .fastMode)
        // Dual-emit the legacy key so pre-rename peers still read the origin marker.
        try c.encodeIfPresent(hydrangeaOriginDeviceID, forKey: .legacyHydrangeaOriginDeviceID)
    }
}

/// The definitive outcome of a correlated start — a mesh-dispatched `ClientMsg.startChat` or a
/// remote surface's own `ClientMsg.startChatDirect` — matched to the request by its `requestID`:
/// the created (or already-created — idempotent dispatch retry) session id, or a human-readable
/// failure. Sent only to the requester.
public struct WireChatStarted: Sendable, Codable, Equatable {
    public let requestID: String
    public let sessionID: SessionID?
    public let error: String?

    public init(requestID: String, sessionID: SessionID? = nil, error: String? = nil) {
        self.requestID = requestID
        self.sessionID = sessionID
        self.error = error
    }
}

/// Capture a new idea into the to-do inbox.
public struct CaptureTodoRequest: Sendable, Codable, Equatable {
    public let text: String
    public let projectID: ProjectID?
    public init(text: String, projectID: ProjectID? = nil) {
        self.text = text
        self.projectID = projectID
    }
}

import Foundation

/// The Intelligence rail, projected over the wire so the phone can render the *same* control the
/// Mac does — and preview the *same* route — without carrying the routing matrix, the provider
/// roster, or the live quota posture on-device (SYNC_PROTOCOL §5.2, the sibling of
/// `WireModelCatalog`).
///
/// Division of labor, and why it is drawn here:
///
/// - **The host owns routing.** `IntelligenceRouter`'s matrix, the connected-provider set, the
///   Settings provider pin, live quota windows and provider incidents all live on the Mac and
///   change without the phone's knowledge. Re-deriving any of that on-device would mean two
///   implementations of the same policy drifting apart — exactly what `WireModelCatalog` exists
///   to prevent for the model pickers. So the host resolves **every** (purpose × level) cell
///   under its current posture and ships the answers: 9 purposes × 5 levels = 45 small rows,
///   recomputed and re-pushed whenever that posture moves.
/// - **The phone owns classification for the preview only.** It runs the shared, deterministic
///   `HeuristicPurposeClassifier` over the draft (sub-millisecond, no model, no round trip) and
///   looks the answer up in `routes`. That is enough to name the route under the rail as the
///   user types, with no per-keystroke traffic.
/// - **The host re-classifies at send.** The phone sends the *level*, never a concrete pair
///   (`StartChatRequest.intelligence`, `ClientMsg.setSessionIntelligence`). The host then runs
///   its own full classifier stack and routes authoritatively, so the phone's cheap preview can
///   never pin a worse model than the Mac would have chosen. A preview that turns out to differ
///   is a preview, and the transcript's routing note records what actually ran.
public struct WireIntelligenceCatalog: Sendable, Codable, Equatable {

    /// One stop on the rail. `rawValue` is `IntelligenceLevel.rawValue` — the number the phone
    /// sends back — carried as an Int rather than a string so a future stop inserted in the
    /// middle of the ladder can't be mistaken for an existing one by name.
    public struct Level: Sendable, Codable, Equatable, Identifiable {
        public let rawValue: Int
        /// "Quick", "Balanced", "Max" — the rail's caption and the phone's accessibility value.
        public let displayName: String
        /// One short sentence for the level menu: what choosing this stop means, in the user's
        /// terms rather than the router's. The phone has no tooltips, so this is the only place
        /// the ladder can explain itself.
        public let blurb: String

        public var id: Int { rawValue }

        public init(rawValue: Int, displayName: String, blurb: String) {
            self.rawValue = rawValue
            self.displayName = displayName
            self.blurb = blurb
        }
    }

    /// What the host's router resolves one (purpose, level) cell to *right now*. Precomputed
    /// against the live provider/quota/incident posture, so an unavailable cell is honest about
    /// it before the user commits a send rather than after.
    public struct Route: Sendable, Codable, Equatable {
        /// `PromptPurpose.rawValue`. Raw-string so a purpose this build doesn't know decodes as
        /// an unmatched row (ignored) rather than failing the whole catalog.
        public let purpose: String
        /// `IntelligenceLevel.rawValue`.
        public let level: Int
        public let model: String
        public let effort: String
        /// The router's own sentence ("Debugging · Max — …"), shown when the user asks why.
        public let reason: String
        /// False when quota has closed every candidate for this cell. The rail dims and the send
        /// button holds, mirroring the Mac's quota hold.
        public let isAvailable: Bool

        public init(
            purpose: String, level: Int, model: String, effort: String,
            reason: String, isAvailable: Bool
        ) {
            self.purpose = purpose
            self.level = level
            self.model = model
            self.effort = effort
            self.reason = reason
            self.isAvailable = isAvailable
        }
    }

    /// The ladder, lowest → highest. Empty ⇒ the host doesn't route (the phone keeps its
    /// model/effort menus).
    public let levels: [Level]
    /// Every resolved cell. Looked up by (purpose, level); a missing cell falls back to the
    /// `general` row, and a missing `general` row leaves the preview blank rather than guessing.
    public let routes: [Route]
    /// Where a fresh composer's rail starts (`ModelCatalog.storedDefaultIntelligenceLevel` on the
    /// host, so the phone opens on the same stop the Mac would).
    public let defaultLevel: Int
    /// The label for the constellation past Max, so the phone doesn't hardcode "Orchestra".
    public let orchestraDisplayName: String
    /// One sentence describing what the constellation does, for the level menu.
    public let orchestraBlurb: String
    /// Whether the host offers Orchestra at all right now (it is a Nucleic Control capability —
    /// the *per-project* gate is `WireProject.isNucleicControlled`, checked on the phone).
    public let orchestraAvailable: Bool

    public init(
        levels: [Level], routes: [Route], defaultLevel: Int,
        orchestraDisplayName: String, orchestraBlurb: String, orchestraAvailable: Bool
    ) {
        self.levels = levels
        self.routes = routes
        self.defaultLevel = defaultLevel
        self.orchestraDisplayName = orchestraDisplayName
        self.orchestraBlurb = orchestraBlurb
        self.orchestraAvailable = orchestraAvailable
    }

    /// The catalog a host that doesn't route projects, and what a client decodes from a host that
    /// predates the field: no ladder, so the phone keeps its manual model/effort pickers.
    public static let empty = WireIntelligenceCatalog(
        levels: [], routes: [], defaultLevel: IntelligenceLevel.fallback.rawValue,
        orchestraDisplayName: "Orchestra", orchestraBlurb: "", orchestraAvailable: false)

    /// Whether this catalog can drive a rail at all.
    public var isRoutable: Bool { !levels.isEmpty }

    // MARK: - Lookups (client-side, pure reads)

    public func level(_ rawValue: Int) -> Level? {
        levels.first { $0.rawValue == rawValue }
    }

    public func displayName(forLevel rawValue: Int) -> String {
        level(rawValue)?.displayName ?? ""
    }

    /// The resolved route for a classified purpose at a level, falling back to the conservative
    /// `general` row when the host didn't send this purpose (a classifier label newer than the
    /// host, or a trimmed catalog). Mirrors the router's own "we couldn't tell" behavior rather
    /// than showing nothing.
    public func route(purpose: PromptPurpose, level rawValue: Int) -> Route? {
        routes.first { $0.purpose == purpose.rawValue && $0.level == rawValue }
            ?? routes.first { $0.purpose == PromptPurpose.general.rawValue && $0.level == rawValue }
    }
}

/// Ask the host what each rail stop resolves to for one concrete context
/// (`ClientMsg.previewIntelligence`), answered by `HostMsg.intelligencePreview` with the same
/// `requestID`.
///
/// `WireIntelligenceCatalog` is a flat table that a client indexes with its own classifier. That is
/// not the routing the host does: the host's classifier stack is richer than the shared heuristic,
/// and an existing chat routes inside its fixed backend lane, a constraint the flat table can't
/// express. A client that wants the rail to name what will actually run asks the host instead,
/// and the host runs its own router for every stop.
///
/// Exactly one context applies. A `sessionID` asks for an existing chat's ladder (its recorded
/// purpose, its lane), the same routing `setSessionIntelligence` applies. Otherwise `prompt` is a
/// new-chat draft the host classifies. Send only when the host advertised
/// `WireCapabilities.canPreviewIntelligence`; an older host throws on the unknown tag.
public struct WireIntelligencePreviewRequest: Sendable, Codable, Equatable {
    /// Client-minted correlation id, echoed on the answer. A client drops an answer whose id is
    /// not its latest request, so a slow reply can never overwrite a newer draft's ladder.
    public let requestID: String
    /// The new-chat draft, with any `/override:` directive already removed. Ignored when
    /// `sessionID` is set.
    public let prompt: String?
    /// The existing chat whose rail is being previewed.
    public let sessionID: SessionID?

    public init(requestID: String, prompt: String? = nil, sessionID: SessionID? = nil) {
        self.requestID = requestID
        self.prompt = prompt
        self.sessionID = sessionID
    }

    /// The longest draft the host classifies. Classification reads the prompt's opening, and a
    /// pasted log must not turn a per-keystroke preview into a large frame on a cellular link.
    public static let promptLimit = 4_000
}

/// The host's answer to `WireIntelligencePreviewRequest`: one resolved route per rail stop, plus
/// the purpose they were routed under. `error` is set (and `routes` empty) when the host could not
/// route this context: routing switched off, an unknown chat, or a guest sender.
public struct WireIntelligencePreview: Sendable, Codable, Equatable {
    public let requestID: String
    /// `PromptPurpose.rawValue` the routes were resolved under.
    public let purpose: String?
    /// One route per stop in the host's ladder. `Route.purpose` repeats `purpose`.
    public let routes: [WireIntelligenceCatalog.Route]
    public let error: String?

    public init(
        requestID: String, purpose: String?, routes: [WireIntelligenceCatalog.Route],
        error: String? = nil
    ) {
        self.requestID = requestID
        self.purpose = purpose
        self.routes = routes
        self.error = error
    }

    /// The resolved route at one stop, if the host sent it.
    public func route(level rawValue: Int) -> WireIntelligenceCatalog.Route? {
        routes.first { $0.level == rawValue }
    }
}

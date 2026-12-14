import Foundation
import HydrangeaProtocol

// The Intelligence rail as a *remote* surface sees it (SYNC_PROTOCOL §5.2).
//
// The Mac's own composers route in the view layer: `NewChatComposer` classifies its draft with
// the full `PromptPurposeService` stack, calls `IntelligenceRouter.route`, and hands the concrete
// (model, effort) to `startChat`. A phone can't do that — the matrix, the connected-provider set,
// the Settings pin, the live quota windows and the provider incidents all live here — and it
// shouldn't: two implementations of one routing policy drift, which is the exact failure
// `WireModelCatalog` was introduced to avoid for the model pickers.
//
// So the split is: the phone names a **stop**, this file resolves it.
//
//   • `wireIntelligenceCatalog` projects the ladder plus every (purpose × level) cell resolved
//     against the current posture — enough for the phone to render the rail and preview a route
//     as the user types, with no per-keystroke round trip.
//   • `routedRemoteSelection` is the authoritative resolve at send time. It classifies the real
//     prompt here (`HeuristicPurposeClassifier` — deterministic and sub-millisecond, the same
//     synchronous path `orchestraWorkerSelection` already routes fan-out workers through, or the
//     bounded model ladder when the user has enabled the cloud lane) and runs the router with
//     this host's live inputs.
//   • `setSessionIntelligence` is the in-session rail: re-route inside the chat's fixed backend
//     lane and apply the result, mirroring the Mac's `applySessionIntelligenceLevel`.
extension AppStore {

    // MARK: - Inputs

    /// Backends with an unresolved provider incident right now. The router demotes these (never
    /// drops them), so a lane with a wobble loses a close call but still runs when it's the only
    /// thing connected. Mirrors the identically-shaped accessor in the Mac's own composers.
    public var degradedRoutingProviders: Set<BackendID> {
        var degraded = Set<BackendID>()
        for feed in statusFeeds where statusFeedHasActiveIncident(feed) {
            switch feed.provider {
            case .claude: degraded.insert(.claudeCode)
            case .openai: degraded.insert(.codex)
            case .xai: degraded.insert(.grok)
            }
        }
        return degraded
    }

    /// The app default a route falls back to when no matrix candidate is reachable. The app layer
    /// pushes `defaultModel`/`defaultEffort` from Settings at launch; a headless/test store that
    /// never got them falls back to the same mid-tier SKU routed Orchestra workers do, so the
    /// fallback is never a surprise bill.
    private var routingFallback: (model: String, effort: String) {
        (defaultModel ?? OrchestrationMode.intelligentWorkerFallbackModel,
         defaultEffort ?? EffortLadder.fallbackEffort)
    }

    /// Route one cell with this host's live posture. The single place every remote routing
    /// decision — preview projection and authoritative send alike — goes through, so the
    /// catalog the phone previews from and the choice its send actually gets can't disagree
    /// about anything except the classifier that named the purpose.
    ///
    /// The Settings pin applies only to an unlocked route. An existing chat's lane is fixed, and
    /// the pin is a preference among lanes. Applying a pin for another lane on top of the lock
    /// filtered out every candidate, so each stop fell back to the default model. The Mac's
    /// in-session rail never passes the pin, so this also keeps the two rails on the same model.
    func routeRemote(
        purpose: PromptPurpose, level: IntelligenceLevel, backendLock: BackendID? = nil,
        fallback: (model: String, effort: String)? = nil
    ) -> IntelligenceRouter.Resolution {
        IntelligenceRouter.route(
            purpose: purpose,
            level: level,
            connected: connectedProviders,
            pinned: backendLock == nil ? intelligencePinnedProviders : [],
            backendLock: backendLock,
            degraded: degradedRoutingProviders,
            limits: intelligenceRoutingLimits,
            codexPro: isCodexPro,
            fallback: fallback ?? routingFallback)
    }

    // MARK: - Rail position

    /// The rail stop whose route best reproduces a concrete `model`/`effort` pair inside
    /// `backendLock`'s lane. This is the one inference the Mac's in-session rail and the published
    /// summary both use, so a chat with no recorded stop shows the same position everywhere.
    ///
    /// Candidates are ranked by, in order: the exact model, then the same backend, then the
    /// nearest cost tier, then the nearest effort, then the nearest stop to `anchor`. The anchor
    /// breaks ties between stops that resolve to the same pair. Callers pass a value that doesn't
    /// depend on the session, such as the app default. Otherwise one chat could land on different
    /// stops depending on what was open before it.
    public func closestIntelligenceLevel(
        toModel model: String,
        effort: String,
        purpose: PromptPurpose,
        backendLock: BackendID,
        anchoredAt anchor: IntelligenceLevel
    ) -> IntelligenceLevel {
        closestIntelligenceLevel(
            toModel: model, effort: effort, purpose: purpose, backendLock: backendLock,
            anchoredAt: anchor, posture: RailRoutingPosture(self))
    }

    /// `closestIntelligenceLevel` against one captured `posture`, memoized on it. Every input
    /// the result depends on is either in the memo key or fixed by the posture, so a hit returns
    /// exactly what the five routes would have.
    func closestIntelligenceLevel(
        toModel model: String,
        effort: String,
        purpose: PromptPurpose,
        backendLock: BackendID,
        anchoredAt anchor: IntelligenceLevel,
        posture: RailRoutingPosture
    ) -> IntelligenceLevel {
        let key = RailRoutingPosture.Key(
            model: model, effort: effort, purpose: purpose, backendLock: backendLock,
            anchor: anchor)
        if let memoized = posture.closest[key] { return memoized }
        let requestedBackend = BackendID.forModel(model)
        // Fall back to the pair itself, as the Mac rail does. An unreachable lane then scores as
        // an exact match at the anchor, rather than as the app default at some other stop.
        let fallback = (model, OrchestrationMode.resolvedEffort(effort) ?? EffortLadder.fallbackEffort)
        var closest = anchor
        var closestScore: [Int]?
        for level in IntelligenceLevel.allCases {
            // `routeRemote` with a backend lock, against the captured posture: a locked route
            // never reads the Settings pin.
            let candidate = IntelligenceRouter.route(
                purpose: purpose,
                level: level,
                connected: posture.connected,
                pinned: [],
                backendLock: backendLock,
                degraded: posture.degraded,
                limits: posture.limits,
                codexPro: posture.codexPro,
                fallback: fallback)
            let score = [
                candidate.model == model ? 0 : 1,
                BackendID.forModel(candidate.model) == requestedBackend ? 0 : 1,
                abs(IntelligenceRouter.costTier(of: candidate.model)
                    - IntelligenceRouter.costTier(of: model)),
                abs(Self.effortRank(candidate.effort) - Self.effortRank(effort)),
                abs(level.rawValue - anchor.rawValue),
            ]
            if closestScore == nil || score.lexicographicallyPrecedes(closestScore!) {
                closest = level
                closestScore = score
            }
        }
        posture.closest[key] = closest
        return closest
    }

    /// The unmemoized inference, routing each stop through `routeRemote` against live state.
    /// Kept as the reference `RemoteIntelligenceLevelMemoTests` checks the memoized path against.
    func referenceClosestIntelligenceLevel(
        toModel model: String,
        effort: String,
        purpose: PromptPurpose,
        backendLock: BackendID,
        anchoredAt anchor: IntelligenceLevel
    ) -> IntelligenceLevel {
        let requestedBackend = BackendID.forModel(model)
        // Fall back to the pair itself, as the Mac rail does. An unreachable lane then scores as
        // an exact match at the anchor, rather than as the app default at some other stop.
        let fallback = (model, OrchestrationMode.resolvedEffort(effort) ?? EffortLadder.fallbackEffort)
        var closest = anchor
        var closestScore: [Int]?
        for level in IntelligenceLevel.allCases {
            let candidate = routeRemote(
                purpose: purpose, level: level, backendLock: backendLock, fallback: fallback)
            let score = [
                candidate.model == model ? 0 : 1,
                BackendID.forModel(candidate.model) == requestedBackend ? 0 : 1,
                abs(IntelligenceRouter.costTier(of: candidate.model)
                    - IntelligenceRouter.costTier(of: model)),
                abs(Self.effortRank(candidate.effort) - Self.effortRank(effort)),
                abs(level.rawValue - anchor.rawValue),
            ]
            if closestScore == nil || score.lexicographicallyPrecedes(closestScore!) {
                closest = level
                closestScore = score
            }
        }
        return closest
    }

    /// The routing posture a locked rail route reads, captured once, plus the inferences already
    /// made against it. `sessionSummaries()` captures one per pass so its rows share it, instead
    /// of each row rebuilding the quota limits and incident set for each of the five stops. Kept
    /// to one pass: the limits are paced against the capture time and the posture moves with
    /// every quota poll, so a posture outliving its pass would serve stale stops.
    @MainActor
    final class RailRoutingPosture {
        struct Key: Hashable {
            let model: String
            let effort: String
            let purpose: PromptPurpose
            let backendLock: BackendID
            let anchor: IntelligenceLevel
        }

        let connected: Set<BackendID>
        let degraded: Set<BackendID>
        let limits: IntelligenceRouter.Limits
        let codexPro: Bool
        var closest: [Key: IntelligenceLevel] = [:]

        convenience init(_ store: AppStore) {
            self.init(
                connected: store.connectedProviders, degraded: store.degradedRoutingProviders,
                limits: store.intelligenceRoutingLimits, codexPro: store.isCodexPro)
        }

        init(
            connected: Set<BackendID>, degraded: Set<BackendID>,
            limits: IntelligenceRouter.Limits, codexPro: Bool
        ) {
            self.connected = connected
            self.degraded = degraded
            self.limits = limits
            self.codexPro = codexPro
        }
    }

    /// Effort ordering for `closestIntelligenceLevel`. Unknown values sort with `high`.
    public static func effortRank(_ effort: String) -> Int {
        switch effort {
        case "low": return 0
        case "medium": return 1
        case "high", "auto": return 2
        case "xhigh": return 3
        case "max": return 4
        case EffortLadder.proEffort: return 5
        default: return 2
        }
    }

    /// The stop this host publishes for `session` as `routedLevel`. That is the recorded stop when
    /// there is one. Otherwise it is the stop the Mac's rail infers from the chat's model and
    /// effort: the chat was started before routing, or its pair was picked by hand. Publishing the
    /// inference means a phone shows the stop the Mac shows. Before this, each device guessed the
    /// stop from the pair on its own, and the guesses could differ.
    ///
    /// Nil when no stop applies: routing is off, the chat's lane isn't in the matrix, or the chat
    /// runs Orchestra, which the rail shows separately.
    ///
    /// `posture` is the routing posture a `sessionSummaries()` pass captured once for all of its
    /// rows. A single-summary caller passes none, and the posture is captured for this call.
    func railIntelligenceLevel(for session: Session, posture: RailRoutingPosture? = nil) -> Int? {
        if let recorded = session.routedLevel { return recorded }
        guard intelligenceRoutingEnabled,
              IntelligenceRouter.supportsInSessionRouting(on: session.backend),
              !OrchestrationMode.isOrchestra(session.effort),
              let model = session.model ?? defaultModel
        else { return nil }
        let effort = EffortLadder.clampedEffort(
            session.effort ?? defaultEffort ?? EffortLadder.fallbackEffort,
            for: model, codexPro: isCodexPro)
        return closestIntelligenceLevel(
            toModel: model,
            effort: effort,
            purpose: session.routedPurpose.flatMap(PromptPurpose.init(rawValue:)) ?? .general,
            backendLock: session.backend,
            anchoredAt: defaultIntelligenceLevel,
            posture: posture ?? RailRoutingPosture(self)
        ).rawValue
    }

    // MARK: - Catalog projection

    /// The rail, projected for a paired device: the ladder with its captions, and every
    /// (purpose × level) cell resolved right now. 45 small rows — cheap enough to rebuild
    /// whenever the posture moves, which is what keeps a phone that has been connected for hours
    /// from previewing a model this Mac can no longer reach.
    ///
    /// `.empty` when the user has turned routing off in Settings: an empty ladder is what tells a
    /// remote to keep its manual model/effort pickers, matching what the Mac shows itself.
    public var wireIntelligenceCatalog: WireIntelligenceCatalog {
        guard intelligenceRoutingEnabled else { return .empty }
        let levels = IntelligenceLevel.allCases.map {
            WireIntelligenceCatalog.Level(
                rawValue: $0.rawValue, displayName: $0.displayName, blurb: Self.blurb(for: $0))
        }
        var routes: [WireIntelligenceCatalog.Route] = []
        routes.reserveCapacity(PromptPurpose.allCases.count * IntelligenceLevel.allCases.count)
        for purpose in PromptPurpose.allCases {
            for level in IntelligenceLevel.allCases {
                let resolution = routeRemote(purpose: purpose, level: level)
                routes.append(WireIntelligenceCatalog.Route(
                    purpose: purpose.rawValue,
                    level: level.rawValue,
                    model: resolution.model,
                    effort: resolution.effort,
                    reason: resolution.reason,
                    isAvailable: resolution.isAvailable))
            }
        }
        return WireIntelligenceCatalog(
            levels: levels,
            routes: routes,
            defaultLevel: defaultIntelligenceLevel.rawValue,
            orchestraDisplayName: "Orchestra",
            orchestraBlurb:
                "Max, plus managed subagents: the work fans out in parallel and one "
                + "supervisor pulls the results together. Nucleic Control projects only.",
            // The per-project half of the gate (`WireProject.isNucleicControlled`) is checked on
            // the device; this is the host-wide half — whether the constellation exists here at
            // all. It always does on an AppStore-backed host, so the phone's rail shows it
            // wherever the project allows it, exactly as the Mac's does.
            orchestraAvailable: true)
    }

    /// One sentence per stop, in the user's terms rather than the router's. The Mac explains the
    /// ladder through hover help; a phone has no hover, so this text is the only place the rail
    /// gets to say what a stop means — it rides the wire so the two devices word it identically.
    private static func blurb(for level: IntelligenceLevel) -> String {
        switch level {
        case .quick: "Cheapest and fastest. Good for typos, renames, and one-line changes."
        case .light: "A small step up. Scoped edits you could describe in a sentence."
        case .balanced: "The everyday default — a mid-tier model at moderate effort."
        case .deep: "More capable models and more thinking. Worth it for real features."
        case .max: "The most capable model this task can use, at its best effort. Costs the most."
        }
    }

    /// Recompute the projected rail and, if anything actually moved, push it to every routing
    /// client. Change-gated on purpose: the posture hooks below fire on a poll cadence, and a
    /// steady state must not re-send an identical 45-row catalog over a metered relay.
    func refreshRemoteIntelligenceCatalog() {
        let next = wireIntelligenceCatalog
        guard next != lastBroadcastIntelligenceCatalog else { return }
        lastBroadcastIntelligenceCatalog = next
        broadcastIntelligenceCatalog(next)
    }

    /// The app layer's entry point after it pushes routing settings into the store: re-resolve
    /// and fan out now, rather than leaving a paired phone on the old policy until the next
    /// provider/quota poll happens to fire. Change-gated like every other posture hook, so the
    /// Settings pane's `onAppear` push is silent when nothing actually moved.
    public func refreshRemoteIntelligenceCatalogAfterSettingsChange() {
        refreshRemoteIntelligenceCatalog()
    }

    // MARK: - Authoritative routing

    /// The (model, effort) a remote-originated prompt should run at, plus the provenance note.
    /// Returns nil when `level` isn't a stop we know or routing is off — the caller then leaves
    /// the request's own model/effort (or the host defaults) in place rather than inventing a pair.
    ///
    /// Classification is the deterministic heuristic rather than the model-backed stack the Mac's
    /// composer awaits: this runs on the connection's own turn, with a phone waiting on the other
    /// end of a possibly-cellular link, and the heuristic answers in well under a millisecond.
    /// It's the same trade `orchestraWorkerSelection` makes for fan-out workers.
    ///
    /// Turning the cloud lane on is the user overriding that trade: they've said a better label is
    /// worth a real model, and a phone's send deserves the same routing quality the Mac's composer
    /// gets. So the ladder runs here too — bounded, and falling back to the heuristic on the
    /// deadline, so a slow or wedged CLI can never hold a remote send open.
    func routedRemoteSelection(
        prompt: String, level rawLevel: Int, backendLock: BackendID? = nil
    ) async -> (model: String, effort: String, routing: RoutingNote)? {
        guard intelligenceRoutingEnabled, let level = IntelligenceLevel(rawValue: rawLevel) else {
            return nil
        }
        let verdict = await remotePurpose(of: prompt)
        let resolution = routeRemote(
            purpose: verdict.purpose, level: level, backendLock: backendLock)
        return (
            resolution.model, resolution.effort,
            RoutingNote(
                purpose: resolution.purpose, level: resolution.level,
                reason: "\(resolution.reason). Classified by "
                    + "\(verdict.source.rawValue): \(verdict.reason)"))
    }

    /// How long a remote send may spend classifying before the heuristic answers instead. Sized
    /// for one cold CLI start (the cloud lane's own deadline is longer, so this is the binding
    /// one) against a person watching a spinner on a phone.
    private static let remoteClassificationDeadline: TimeInterval = 12

    /// The purpose a remote-originated prompt routes on. With the cloud lane off this is exactly
    /// what it has always been — the sub-millisecond heuristic. With it on, the same ladder the
    /// Mac's composer uses runs here: the heuristic still answers outright when it is sure (so the
    /// definite prompts cost a phone no round trip at all), then the bundled model, then the cloud
    /// model for what neither could call confidently. AFM and the agent-CLI escalation are
    /// deliberately not in this ladder — they are the *composer's* patience, spent against a
    /// debounce timer, not a waiting phone.
    private func remotePurpose(of prompt: String) async -> PurposeVerdict {
        guard let cloud = CloudPurposeClassifier.resolved(connected: connectedProviders) else {
            return HeuristicPurposeClassifier.classify(prompt)
        }
        let modelClassifier = purposeModelClassifier
        let classified = await withTimeout(Self.remoteClassificationDeadline) {
            await LayeredPurposeClassifier.classify(
                prompt, modelClassifier: modelClassifier, cloud: cloud,
                intelligence: nil, escalation: nil)
        }
        return classified ?? HeuristicPurposeClassifier.classify(prompt)
    }

    // MARK: - Per-context preview

    /// Resolve every rail stop for one remote context (`ClientMsg.previewIntelligence`).
    ///
    /// The projected catalog is a flat (purpose × level) table that the phone indexes with the
    /// shared heuristic. That can't express what this host actually does: a new chat is classified
    /// by `remotePurpose` (the cloud lane when it's on), and an existing chat routes inside its own
    /// backend lane. So the phone asks, and this answers with exactly the routing the matching
    /// verb will apply:
    ///
    /// - **New chat:** the draft is classified by `remotePurpose`, the classifier a remote send
    ///   uses, and every stop is routed unlocked, with the Settings provider pin. The phone sends
    ///   the pair it shows, so this is also the pair the chat starts on.
    /// - **Existing chat:** the recorded purpose (or `general`) inside the chat's backend lane,
    ///   exactly what `setSessionIntelligence` resolves when the rail lands on a stop.
    public func previewIntelligence(
        _ request: WireIntelligencePreviewRequest
    ) async -> WireIntelligencePreview {
        func refused(_ why: String) -> WireIntelligencePreview {
            WireIntelligencePreview(
                requestID: request.requestID, purpose: nil, routes: [], error: why)
        }
        guard intelligenceRoutingEnabled else {
            return refused("Intelligence routing is switched off on this Mac.")
        }

        let purpose: PromptPurpose
        let backendLock: BackendID?
        if let id = request.sessionID {
            guard let controller = await remoteController(for: id) else {
                return refused("no such session")
            }
            let session = await controller.snapshot.session
            purpose = session.routedPurpose.flatMap(PromptPurpose.init(rawValue:)) ?? .general
            backendLock = session.backend
        } else {
            let prompt = String((request.prompt ?? "").prefix(WireIntelligencePreviewRequest.promptLimit))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else { return refused("There is no prompt to route yet.") }
            purpose = await remotePurpose(of: prompt).purpose
            backendLock = nil
        }

        let routes = IntelligenceLevel.allCases.map { level in
            let resolution = routeRemote(purpose: purpose, level: level, backendLock: backendLock)
            return WireIntelligenceCatalog.Route(
                purpose: purpose.rawValue,
                level: level.rawValue,
                model: resolution.model,
                effort: resolution.effort,
                reason: resolution.reason,
                isAvailable: resolution.isAvailable)
        }
        return WireIntelligencePreview(
            requestID: request.requestID, purpose: purpose.rawValue, routes: routes)
    }

    /// Move an existing chat's rail (`ClientMsg.setSessionIntelligence`). Re-routes inside the
    /// chat's own backend lane — a session's provider is fixed at creation, so the rail may change
    /// the model *within* that lane and the effort, never the provider — then applies the pair and
    /// records the provenance, which is exactly what the Mac's in-session rail does.
    ///
    /// A stop whose every candidate is quota-blocked is refused rather than applied: the phone's
    /// rail springs back and shows the router's reason, instead of silently parking the chat on a
    /// model that will reject its next turn.
    ///
    /// An Orchestra chat's rail is refused outright, exactly as the Mac's is locked: its model is
    /// the supervisor from Settings rather than a rail stop, and its workers and write scopes were
    /// granted for the mode — so a stop from a phone would have quietly dropped the fan-out and
    /// changed the supervisor's model mid-conversation.
    public func setSessionIntelligence(_ id: SessionID, level rawLevel: Int) async throws {
        guard let controller = await remoteController(for: id) else {
            throw WireError(code: .unknownSession, message: "no such session", sessionID: id)
        }
        let snapshot = await controller.snapshot.session
        guard let level = IntelligenceLevel(rawValue: rawLevel) else {
            throw WireError(
                code: .unsupported, message: "no such Intelligence level", sessionID: id)
        }
        let isOrchestra = OrchestrationMode.isOrchestra(snapshot.effort)
            && projectSummary(snapshot.projectID)?.isNucleicControlled == true
        guard !isOrchestra else {
            throw WireError(
                code: .unsupported,
                message: "This chat runs Orchestra — its Intelligence level is fixed at the "
                    + "supervisor configured in Settings.",
                sessionID: id)
        }
        // Reuse the purpose the chat was routed under, exactly as the Mac's in-session rail does:
        // moving the rail changes the *budget*, not what the chat is for, so re-classifying here
        // could quietly swap lanes mid-conversation. A chat with no recorded purpose (started
        // before routing, or pinned by hand) routes as `.general`, the same default the Mac's rail
        // and the phone's preview use. Classifying the title here made the phone preview one
        // model and land on another.
        let purpose = snapshot.routedPurpose.flatMap(PromptPurpose.init(rawValue:)) ?? .general
        let resolution = routeRemote(
            purpose: purpose, level: level, backendLock: snapshot.backend)
        guard resolution.isAvailable else {
            throw WireError(code: .unsupported, message: resolution.reason, sessionID: id)
        }
        await controller.setModel(resolution.model)
        await controller.setEffort(resolution.effort)
        await controller.setRoutingNote(RoutingNote(resolution))
        await pushRemoteSessionSummary(for: controller, id: id)
    }
}

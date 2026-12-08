import Foundation
import HydrangeaProtocol

/// An app-originated offer to move an Intelligence-routed chat onto the model that now fits its
/// work. This is deliberately a core value rather than a wire event: v1 offers are Mac-local, while
/// the accepted switch is already reflected by the ordinary Session and transcript projections.
public struct ContextSwitchOffer: Identifiable, Sendable, Equatable {
    /// What produced the drift signal. A draft carries the exact text that justified the offer so
    /// acceptance cannot accidentally hand a different prompt to the new engine; a settled-turn
    /// offer points at the canonical turn boundary in the transcript.
    public enum Trigger: Sendable, Equatable {
        case draft(String)
        case turnEnd(seq: UInt64)
    }

    /// One card morphs through the handover lifecycle instead of stacking transient banners.
    public enum Phase: Sendable, Equatable {
        case offered
        case preparing
        case failed(message: String)
    }

    /// Dismissals are keyed only by the new situation the user was shown. Trigger source, effort,
    /// and classifier mechanics do not change that identity; a different purpose or model does.
    public struct Identity: Sendable, Equatable, Hashable {
        public var toPurpose: PromptPurpose
        public var model: String

        public init(toPurpose: PromptPurpose, model: String) {
            self.toPurpose = toPurpose
            self.model = model
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(toPurpose.rawValue)
            hasher.combine(model)
        }
    }

    public let id: UUID
    public let sessionID: SessionID
    public let fromPurpose: PromptPurpose
    public let toPurpose: PromptPurpose
    public let level: IntelligenceLevel
    public var resolution: IntelligenceRouter.Resolution
    public let trigger: Trigger
    public let verdict: PurposeVerdict
    public var phase: Phase

    public init(
        id: UUID = UUID(), sessionID: SessionID, fromPurpose: PromptPurpose,
        toPurpose: PromptPurpose, level: IntelligenceLevel,
        resolution: IntelligenceRouter.Resolution, trigger: Trigger,
        verdict: PurposeVerdict, phase: Phase = .offered
    ) {
        self.id = id
        self.sessionID = sessionID
        self.fromPurpose = fromPurpose
        self.toPurpose = toPurpose
        self.level = level
        self.resolution = resolution
        self.trigger = trigger
        self.verdict = verdict
        self.phase = phase
    }

    public var identity: Identity {
        Identity(toPurpose: toPurpose, model: resolution.model)
    }

    /// Routing candidates are concrete catalog SKUs, so this is non-nil for every valid offer.
    /// Keeping it derived prevents backend and model from drifting apart while an offer is visible.
    public var targetBackend: BackendID? {
        BackendID.forModel(resolution.model)
    }
}

/// The live routing inputs that can change while an offer is sitting in the composer. The same
/// value shape feeds initial resolution and accept-time re-resolution, making quota, incident, pin,
/// and account changes impossible to bypass by accepting a stale card.
public struct ContextSwitchRoutingContext: Sendable, Equatable {
    public var connected: Set<BackendID>
    public var pinned: Set<BackendID>
    public var degraded: Set<BackendID>
    public var limits: IntelligenceRouter.Limits
    public var codexPro: Bool
    public var fallbackModel: String
    public var fallbackEffort: String

    public init(
        connected: Set<BackendID>, pinned: Set<BackendID> = [],
        degraded: Set<BackendID> = [], limits: IntelligenceRouter.Limits = .init(),
        codexPro: Bool = false, fallbackModel: String, fallbackEffort: String
    ) {
        self.connected = connected
        self.pinned = pinned
        self.degraded = degraded
        self.limits = limits
        self.codexPro = codexPro
        self.fallbackModel = fallbackModel
        self.fallbackEffort = fallbackEffort
    }
}

/// A resolved switch destination plus the routed baseline it was compared with.
public struct ContextSwitchTarget: Sendable, Equatable {
    public var fromPurpose: PromptPurpose
    public var level: IntelligenceLevel
    public var backend: BackendID
    public var resolution: IntelligenceRouter.Resolution

    public init(
        fromPurpose: PromptPurpose, level: IntelligenceLevel, backend: BackendID,
        resolution: IntelligenceRouter.Resolution
    ) {
        self.fromPurpose = fromPurpose
        self.level = level
        self.backend = backend
        self.resolution = resolution
    }
}

/// Why a detected purpose cannot currently produce a switch destination. Associated router prose
/// is retained for the accept flow's failure card, but never shown on the initial offer.
public enum ContextSwitchTargetFailure: Error, Sendable, Equatable {
    case missingRoutingNote
    case samePurpose
    case unavailable(reason: String)
    case sameModel
    case unknownBackend(model: String)
}

/// Pure target selection for Context Switch. The absence of `backendLock` is load-bearing: an
/// accepted offer is the one consented path where Intelligence may cross live-session lanes.
public enum ContextSwitchTargetResolver {
    public static func resolve(
        session: Session, detectedPurpose: PromptPurpose,
        routing: ContextSwitchRoutingContext
    ) -> Result<ContextSwitchTarget, ContextSwitchTargetFailure> {
        guard
            let rawPurpose = session.routedPurpose,
            let fromPurpose = PromptPurpose(rawValue: rawPurpose),
            let rawLevel = session.routedLevel,
            let level = IntelligenceLevel(rawValue: rawLevel)
        else {
            return .failure(.missingRoutingNote)
        }
        guard detectedPurpose != fromPurpose else { return .failure(.samePurpose) }

        var resolution = IntelligenceRouter.route(
            purpose: detectedPurpose,
            level: level,
            connected: routing.connected,
            pinned: routing.pinned,
            backendLock: nil,
            degraded: routing.degraded,
            limits: routing.limits,
            codexPro: routing.codexPro,
            fallback: (routing.fallbackModel, routing.fallbackEffort))
        resolution.effort = EffortLadder.clampedEffort(
            resolution.effort, for: resolution.model, codexPro: routing.codexPro)

        guard resolution.isAvailable else {
            return .failure(.unavailable(reason: resolution.reason))
        }
        guard resolution.model != session.model else { return .failure(.sameModel) }
        guard let backend = BackendID.forModel(resolution.model) else {
            return .failure(.unknownBackend(model: resolution.model))
        }
        return .success(ContextSwitchTarget(
            fromPurpose: fromPurpose, level: level, backend: backend,
            resolution: resolution))
    }
}

/// The complete reason an offer was not produced. Keeping these distinctions in core makes the
/// canary's would-have-offered diagnostics useful without exposing classifier details in the UI.
public enum ContextSwitchIneligibility: Sendable, Equatable {
    case featureDisabled
    case missingRoutingNote
    case orchestra
    case spawnedSession
    case sessionBusy
    case sessionNotAwaitingInput(status: SessionStatus)
    case pendingApproval
    case muted
    case insufficientConfidence
    case unclassifiablePurpose
    case target(ContextSwitchTargetFailure)
    case cooldown
}

public enum ContextSwitchEvaluation: Sendable, Equatable {
    case offer(ContextSwitchOffer)
    case ineligible(ContextSwitchIneligibility)
}

/// Combines the two settled-turn classifier answers. The user prompt wins whenever it carries a
/// HIGH divergent signal. Reply-only drift is deliberately narrower: it must be HIGH, declarative
/// rather than a question, and the prompt must be routed-purpose/general/LOW instead of pointing at
/// a competing purpose.
public enum ContextSwitchTurnVerdict {
    public static func select(
        prompt: PurposeVerdict, reply: PurposeVerdict?,
        routedPurpose: PromptPurpose, replyEndsInQuestion: Bool
    ) -> PurposeVerdict? {
        if prompt.confidence == .high,
           prompt.purpose != routedPurpose,
           PromptPurpose.actionable.contains(prompt.purpose)
        {
            return prompt
        }
        guard let reply,
              reply.confidence == .high,
              reply.purpose != routedPurpose,
              PromptPurpose.actionable.contains(reply.purpose),
              !replyEndsInQuestion
        else { return nil }

        let promptDoesNotContradict =
            prompt.purpose == routedPurpose
            || prompt.purpose == .general
            || prompt.confidence == .low
        return promptDoesNotContradict ? reply : nil
    }
}

/// Identity-keyed, per-session cooldown state. It is intentionally in-memory: only the explicit
/// "don't offer again" choice persists on Session; ordinary declines disappear on app restart.
public struct ContextSwitchThrottle: Sendable, Equatable {
    private struct Key: Sendable, Hashable {
        var sessionID: SessionID
        var identity: ContextSwitchOffer.Identity
    }

    private enum Suppression: Sendable, Equatable {
        case declined(userTurn: UInt64, at: Date)
        case implicitDecline(userTurn: UInt64)
    }

    // Central v1 tunables. "Whichever is later" means a full decline remains suppressed until
    // BOTH the turn and wall-clock thresholds have elapsed.
    static let declineUserTurns: UInt64 = 10
    static let declineInterval: TimeInterval = 20 * 60
    static let implicitDeclineUserTurns: UInt64 = 2

    private var suppressions: [Key: Suppression] = [:]

    public init() {}

    public mutating func decline(
        sessionID: SessionID, identity: ContextSwitchOffer.Identity,
        atUserTurn userTurn: UInt64, now: Date
    ) {
        suppressions[Key(sessionID: sessionID, identity: identity)] =
            .declined(userTurn: userTurn, at: now)
    }

    public mutating func decline(
        _ offer: ContextSwitchOffer, atUserTurn userTurn: UInt64, now: Date
    ) {
        decline(
            sessionID: offer.sessionID, identity: offer.identity,
            atUserTurn: userTurn, now: now)
    }

    public mutating func implicitlyDecline(
        sessionID: SessionID, identity: ContextSwitchOffer.Identity,
        atUserTurn userTurn: UInt64
    ) {
        suppressions[Key(sessionID: sessionID, identity: identity)] =
            .implicitDecline(userTurn: userTurn)
    }

    public mutating func implicitlyDecline(
        _ offer: ContextSwitchOffer, atUserTurn userTurn: UInt64
    ) {
        implicitlyDecline(
            sessionID: offer.sessionID, identity: offer.identity,
            atUserTurn: userTurn)
    }

    public func isSuppressed(
        sessionID: SessionID, identity: ContextSwitchOffer.Identity,
        atUserTurn userTurn: UInt64, now: Date
    ) -> Bool {
        guard let suppression = suppressions[Key(sessionID: sessionID, identity: identity)]
        else { return false }
        switch suppression {
        case .declined(let declinedTurn, let declinedAt):
            return elapsedTurns(since: declinedTurn, current: userTurn) < Self.declineUserTurns
                || now < declinedAt.addingTimeInterval(Self.declineInterval)
        case .implicitDecline(let declinedTurn):
            return elapsedTurns(since: declinedTurn, current: userTurn)
                < Self.implicitDeclineUserTurns
        }
    }

    public func isSuppressed(
        _ offer: ContextSwitchOffer, atUserTurn userTurn: UInt64, now: Date
    ) -> Bool {
        isSuppressed(
            sessionID: offer.sessionID, identity: offer.identity,
            atUserTurn: userTurn, now: now)
    }

    /// Acceptance re-baselines the whole chat, so every old-purpose cooldown is stale.
    public mutating func accept(sessionID: SessionID) {
        suppressions = suppressions.filter { $0.key.sessionID != sessionID }
    }

    public mutating func accept(_ offer: ContextSwitchOffer) {
        accept(sessionID: offer.sessionID)
    }

    /// Drop transient state when a session is deleted or transferred away.
    public mutating func removeSession(_ sessionID: SessionID) {
        accept(sessionID: sessionID)
    }

    private func elapsedTurns(since start: UInt64, current: UInt64) -> UInt64 {
        current >= start ? current - start : 0
    }
}

/// Shared preflight + verdict policy for draft-time and turn-end detection. Call `preflight` before
/// scheduling either local classifier; call `evaluate` once a verdict exists.
public enum ContextSwitchEvaluator {
    /// Returns nil only when classification is worth doing. `controllerIsIdle` is explicit because
    /// status can already say `awaitingInput` while a backend's final run task is still unwinding.
    public static func preflight(
        session: Session, enabled: Bool, controllerIsIdle: Bool,
        hasPendingApproval: Bool
    ) -> ContextSwitchIneligibility? {
        guard enabled else { return .featureDisabled }
        guard
            session.routedPurpose.flatMap(PromptPurpose.init(rawValue:)) != nil,
            session.routedLevel.flatMap(IntelligenceLevel.init(rawValue:)) != nil
        else { return .missingRoutingNote }
        guard !OrchestrationMode.isOrchestra(session.effort) else { return .orchestra }
        guard session.spawnedBySessionID == nil else { return .spawnedSession }
        guard controllerIsIdle else { return .sessionBusy }
        guard session.status == .awaitingInput else {
            return session.status.hasTurnInFlight
                ? .sessionBusy : .sessionNotAwaitingInput(status: session.status)
        }
        guard !hasPendingApproval else { return .pendingApproval }
        guard !session.contextSwitchMuted else { return .muted }
        return nil
    }

    public static func evaluate(
        session: Session, verdict: PurposeVerdict, trigger: ContextSwitchOffer.Trigger,
        routing: ContextSwitchRoutingContext, throttle: ContextSwitchThrottle,
        currentUserTurn: UInt64, now: Date, enabled: Bool,
        controllerIsIdle: Bool, hasPendingApproval: Bool,
        offerID: UUID = UUID()
    ) -> ContextSwitchEvaluation {
        if let failure = preflight(
            session: session, enabled: enabled, controllerIsIdle: controllerIsIdle,
            hasPendingApproval: hasPendingApproval)
        {
            return .ineligible(failure)
        }
        guard verdict.confidence == .high else {
            return .ineligible(.insufficientConfidence)
        }
        guard PromptPurpose.actionable.contains(verdict.purpose) else {
            return .ineligible(.unclassifiablePurpose)
        }

        let target: ContextSwitchTarget
        switch ContextSwitchTargetResolver.resolve(
            session: session, detectedPurpose: verdict.purpose, routing: routing)
        {
        case .success(let resolved):
            target = resolved
        case .failure(let failure):
            return .ineligible(.target(failure))
        }

        let identity = ContextSwitchOffer.Identity(
            toPurpose: verdict.purpose, model: target.resolution.model)
        guard !throttle.isSuppressed(
            sessionID: session.id, identity: identity,
            atUserTurn: currentUserTurn, now: now)
        else { return .ineligible(.cooldown) }

        return .offer(ContextSwitchOffer(
            id: offerID,
            sessionID: session.id,
            fromPurpose: target.fromPurpose,
            toPurpose: verdict.purpose,
            level: target.level,
            resolution: target.resolution,
            trigger: trigger,
            verdict: verdict))
    }
}

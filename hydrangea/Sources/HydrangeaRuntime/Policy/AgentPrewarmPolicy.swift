import Foundation
import HydrangeaProtocol

/// Host facts, read on every standby pass. Missing staging is deliberately a cold-path result.
public struct AgentPrewarmObservation: Sendable {
    public var identity: AgentPrewarmIdentity
    public var elected: Bool
    public var optedOut: Bool
    public var standbyPresent: Bool
    public var materialStagedAtFinalPath: Bool
    public var lastActivity: Date
    public init(identity: AgentPrewarmIdentity, elected: Bool, optedOut: Bool = false,
                standbyPresent: Bool = true, materialStagedAtFinalPath: Bool,
                lastActivity: Date) {
        self.identity = identity
        self.elected = elected
        self.optedOut = optedOut
        self.standbyPresent = standbyPresent
        self.materialStagedAtFinalPath = materialStagedAtFinalPath
        self.lastActivity = lastActivity
    }
}

/// One reservation per session, including an asynchronous spawn. Demotion invalidates the
/// reservation before awaiting teardown, so a late spawn can never resurrect it.
public actor AgentPrewarmPolicy {
    public struct Configuration: Sendable {
        public var idleBudget: TimeInterval
        /// How long changed material (lane cursor, native revision, workspace generation) must
        /// hold still before the warm process is replaced. Until then the existing process
        /// stays, and a promotion still needs an exact identity match, so a stale one goes cold.
        public var settleInterval: TimeInterval
        public init(idleBudget: TimeInterval = 60, settleInterval: TimeInterval = 10) {
            self.idleBudget = idleBudget.isFinite ? max(0, idleBudget) : 60
            self.settleInterval = settleInterval.isFinite ? max(0, settleInterval) : 10
        }
    }
    private struct Entry {
        let token: UUID
        let identity: AgentPrewarmIdentity
        let backend: any AgentBackendPrewarm
        var task: Task<AgentPrewarmHandle, Error>?
        var handle: AgentPrewarmHandle?
        var promoting = false
        var discarding = false
        var expiry: Task<Void, Never>?
        var lastActivity: Date?
    }
    private var entries: [SessionID: Entry] = [:]
    private var consumed: [SessionID: AgentPrewarmIdentity] = [:]
    private let configuration: Configuration
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    public init(configuration: Configuration = .init(),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
                    try await Task.sleep(for: .seconds($0))
                }) {
        self.configuration = configuration
        self.sleep = sleep
    }

    public func reconcile(
        _ observations: [AgentPrewarmObservation], now: Date,
        prepare: @Sendable (AgentPrewarmIdentity) async throws
            -> (any AgentBackendPrewarm, AgentPrewarmRequest)?
    ) async {
        let eligible = Dictionary(observations.filter {
            $0.elected && !$0.optedOut && $0.standbyPresent && $0.materialStagedAtFinalPath
                && now.timeIntervalSince($0.lastActivity) < configuration.idleBudget
        }.map { ($0.identity.sessionID, $0.identity) }, uniquingKeysWith: { first, _ in first })
        for (id, reservation) in pending where eligible[id] != reservation.identity {
            pending[id] = nil
        }
        for id in Array(settling.keys) where eligible[id] == nil || eligible[id] == entries[id]?.identity {
            settling[id] = nil
        }
        for (id, entry) in entries where eligible[id] != entry.identity {
            // Still the elected standby with changed material: keep the warm process until the
            // new identity has held still for the settle interval. Each replacement restarts the
            // window, so a process is never replaced more than once per interval.
            if let next = eligible[id], configuration.settleInterval > 0, !entry.promoting {
                if settling[id]?.identity != next { settling[id] = (next, now) }
                if let since = settling[id]?.since,
                   now.timeIntervalSince(since) < configuration.settleInterval { continue }
            }
            settling[id] = nil
            await discard(id)
        }
        for observation in observations where eligible[observation.identity.sessionID] != nil {
            armExpiry(observation, now: now)
        }
        for (id, identity) in eligible where entries[id] == nil && pending[id] == nil
            && consumed[id] != identity {
            // Reserve before the factory awaits too. A separate token guards that await.
            let token = UUID()
            pending[id] = (token, identity)
            defer { if pending[id]?.token == token { pending[id] = nil } }
            do {
                guard let (backend, request) = try await prepare(identity),
                      pending[id]?.token == token, entries[id] == nil,
                      request.identity == identity else { continue }
                entries[id] = Entry(token: token, identity: identity, backend: backend)
                if let observation = observations.first(where: { $0.identity == identity }) {
                    armExpiry(observation, now: now)
                }
                let task = Task { try await backend.prewarm(for: request) }
                entries[id]?.task = task
                let handle = try await task.value
                guard entries[id]?.token == token, entries[id]?.discarding == false else {
                    // discard owns the pending task as well as the resulting handle.
                    continue
                }
                entries[id]?.handle = handle
            } catch {
                if entries[id]?.token == token, entries[id]?.discarding == false { entries[id] = nil }
            }
            if pending[id]?.token == token { pending[id] = nil }
        }
    }
    private var settling: [SessionID: (identity: AgentPrewarmIdentity, since: Date)] = [:]
    private var pending: [SessionID: (token: UUID, identity: AgentPrewarmIdentity)] = [:]

    /// Called only after the host's generation CAS and second-path confirmation. Refresh may
    /// fail; failure tears down and lets the caller use the ordinary cold backend.
    public func promote(
        _ identity: AgentPrewarmIdentity, claimedGeneration: UInt64,
        refreshCredentials: @Sendable () async throws -> Void
    ) async -> (any AgentBackend)? {
        let id = identity.sessionID
        guard var entry = entries[id], entry.identity == identity, !entry.promoting, !entry.discarding,
              let handle = entry.handle, identity.ownerGeneration < UInt64.max,
              claimedGeneration == identity.ownerGeneration + 1 else { return nil }
        entry.promoting = true
        entries[id] = entry
        do {
            try await refreshCredentials()
            guard entries[id]?.token == entry.token, entries[id]?.discarding == false else { return nil }
            try await entry.backend.promote(handle, claimedGeneration: claimedGeneration)
            guard entries[id]?.token == entry.token, entries[id]?.discarding == false else {
                await entry.backend.discard(handle)
                return nil
            }
            entries[id] = nil
            entry.expiry?.cancel()
            consumed[id] = identity
            // After the claim B7 may wait for the user indefinitely. Hand ownership to the
            // controller, but bound the still-inert attachment until it accepts its first input.
            Task { [sleep, backend = entry.backend, budget = configuration.idleBudget] in
                do { try await sleep(budget) } catch { return }
                await backend.discardIfIdle(handle)
            }
            return entry.backend
        } catch {
            if entries[id]?.token == entry.token { entries[id] = nil }
            entry.expiry?.cancel()
            await entry.backend.discard(handle)
            return nil
        }
    }

    public func discard(_ id: SessionID) async {
        pending[id] = nil
        guard let entry = entries[id], !entry.discarding else { return }
        entries[id]?.discarding = true
        entry.expiry?.cancel()
        entry.task?.cancel()
        if let handle = entry.handle { await entry.backend.discard(handle) }
        else if let handle = try? await entry.task?.value { await entry.backend.discard(handle) }
        if entries[id]?.token == entry.token { entries[id] = nil }
    }

    private func armExpiry(_ observation: AgentPrewarmObservation, now: Date) {
        let id = observation.identity.sessionID
        guard let entry = entries[id], !entry.discarding,
              entry.lastActivity != observation.lastActivity else { return }
        entry.expiry?.cancel()
        entries[id]?.lastActivity = observation.lastActivity
        let delay = min(configuration.idleBudget,
            max(0, configuration.idleBudget - now.timeIntervalSince(observation.lastActivity)))
        entries[id]?.expiry = Task { [weak self, sleep] in
            do { try await sleep(delay); try Task.checkCancellation() }
            catch { return }
            await self?.expire(id, token: entry.token, activity: observation.lastActivity)
        }
    }

    private func expire(_ id: SessionID, token: UUID, activity: Date) async {
        guard entries[id]?.token == token, entries[id]?.lastActivity == activity else { return }
        await discard(id)
    }
}

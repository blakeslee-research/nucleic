import Foundation
import HydrangeaProtocol

struct CorrelationIdentity: Hashable, Sendable {
    let generationID: UInt64
    let peerDeviceID: String
    let requestID: String
}

struct PendingCorrelation<Outcome: Sendable>: Sendable {
    let token: UUID
    let continuation: CheckedContinuation<Outcome, Error>
    let timeoutTask: Task<Void, Never>
}

enum HydrangeaCorrelationKind: Sendable {
    case chatStarted
    case projectCreated
}

extension HydrangeaNode {
    func runCorrelatedRequest<Outcome: Sendable>(
        kind: HydrangeaCorrelationKind,
        requestID: String?,
        peerDeviceID: String,
        options: HydrangeaRequestOptions,
        send: @escaping @Sendable (any HydrangeaPeerClientRuntime) async -> Bool
    ) async throws -> Outcome {
        guard let requestID,
              let committed = currentCommittedClient()
        else { throw HydrangeaRemoteRequestError.meshOffline }
        let identity = CorrelationIdentity(
            generationID: committed.generationID,
            peerDeviceID: peerDeviceID,
            requestID: requestID)
        let token = UUID()
        let timeout = Duration.seconds(max(0, options.timeoutSeconds))

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Outcome, Error>) in
                guard installCorrelation(
                    kind: kind,
                    identity: identity,
                    token: token,
                    continuation: continuation,
                    timeout: timeout)
                else { return }

                // Registration above is actor-synchronous. The send cannot run until the waiter is
                // visible, closing the app implementation's immediate-reply loss window.
                Task { [weak self] in
                    guard let self else { return }
                    let sent = await send(committed.runtime)
                    guard sent else {
                        await self.settleCorrelationFailure(
                            kind: kind,
                            identity: identity,
                            token: token,
                            error: .meshOffline)
                        return
                    }
                    await self.cancelCorrelationIfTaskCancelled(
                        kind: kind,
                        identity: identity,
                        token: token)
                }
            }
        } onCancel: { [weak self] in
            Task {
                await self?.settleCorrelationFailure(
                    kind: kind,
                    identity: identity,
                    token: token,
                    error: .cancelled)
            }
        }
    }

    private func installCorrelation<Outcome: Sendable>(
        kind: HydrangeaCorrelationKind,
        identity: CorrelationIdentity,
        token: UUID,
        continuation: CheckedContinuation<Outcome, Error>,
        timeout: Duration
    ) -> Bool {
        let timeoutTask = Task { [weak self] in
            do { try await self?.serverDependencies.clock.sleep(timeout) }
            catch { return }
            guard !Task.isCancelled else { return }
            await self?.settleCorrelationFailure(
                kind: kind,
                identity: identity,
                token: token,
                error: .timedOut)
        }
        switch kind {
        case .chatStarted:
            guard chatStartedWaiters[identity] == nil,
                  let typed = continuation as? CheckedContinuation<WireChatStarted, Error>
            else {
                timeoutTask.cancel()
                continuation.resume(throwing: HydrangeaRemoteRequestError.duplicateRequestID)
                return false
            }
            chatStartedWaiters[identity] = PendingCorrelation(
                token: token,
                continuation: typed,
                timeoutTask: timeoutTask)
        case .projectCreated:
            guard projectCreatedWaiters[identity] == nil,
                  let typed = continuation as? CheckedContinuation<WireProjectCreated, Error>
            else {
                timeoutTask.cancel()
                continuation.resume(throwing: HydrangeaRemoteRequestError.duplicateRequestID)
                return false
            }
            projectCreatedWaiters[identity] = PendingCorrelation(
                token: token,
                continuation: typed,
                timeoutTask: timeoutTask)
        }
        if Task.isCancelled {
            settleCorrelationFailure(
                kind: kind,
                identity: identity,
                token: token,
                error: .cancelled)
            return false
        }
        return true
    }

    private func cancelCorrelationIfTaskCancelled(
        kind: HydrangeaCorrelationKind,
        identity: CorrelationIdentity,
        token: UUID
    ) {
        guard Task.isCancelled else { return }
        settleCorrelationFailure(
            kind: kind,
            identity: identity,
            token: token,
            error: .cancelled)
    }

    func receiveChatStarted(
        _ outcome: WireChatStarted,
        from peerDeviceID: String,
        generationID: UInt64
    ) {
        let identity = CorrelationIdentity(
            generationID: generationID,
            peerDeviceID: peerDeviceID,
            requestID: outcome.requestID)
        guard let pending = chatStartedWaiters[identity] else { return }
        settleChatStarted(
            outcome,
            identity: identity,
            token: pending.token)
    }

    func receiveProjectCreated(
        _ outcome: WireProjectCreated,
        from peerDeviceID: String,
        generationID: UInt64
    ) {
        guard let requestID = outcome.requestID else { return }
        let identity = CorrelationIdentity(
            generationID: generationID,
            peerDeviceID: peerDeviceID,
            requestID: requestID)
        guard let pending = projectCreatedWaiters[identity] else { return }
        settleProjectCreated(
            outcome,
            identity: identity,
            token: pending.token)
    }

    private func settleCorrelationFailure(
        kind: HydrangeaCorrelationKind,
        identity: CorrelationIdentity,
        token: UUID,
        error: HydrangeaRemoteRequestError
    ) {
        switch kind {
        case .chatStarted:
            guard let pending = chatStartedWaiters[identity], pending.token == token else {
                return
            }
            // Removal is the sole first-writer-wins guard for reply/timeout/cancel/stop races.
            chatStartedWaiters[identity] = nil
            pending.timeoutTask.cancel()
            pending.continuation.resume(throwing: error)
        case .projectCreated:
            guard let pending = projectCreatedWaiters[identity], pending.token == token else {
                return
            }
            projectCreatedWaiters[identity] = nil
            pending.timeoutTask.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    private func settleChatStarted(
        _ outcome: WireChatStarted,
        identity: CorrelationIdentity,
        token: UUID
    ) {
        guard let pending = chatStartedWaiters[identity], pending.token == token else { return }
        chatStartedWaiters[identity] = nil
        pending.timeoutTask.cancel()
        pending.continuation.resume(returning: outcome)
        eventsContinuation.yield(.dispatchOutcome(.chatStarted(
            generationID: identity.generationID,
            peerDeviceID: identity.peerDeviceID,
            outcome: outcome)))
    }

    private func settleProjectCreated(
        _ outcome: WireProjectCreated,
        identity: CorrelationIdentity,
        token: UUID
    ) {
        guard let pending = projectCreatedWaiters[identity], pending.token == token else { return }
        projectCreatedWaiters[identity] = nil
        pending.timeoutTask.cancel()
        pending.continuation.resume(returning: outcome)
        eventsContinuation.yield(.dispatchOutcome(.projectCreated(
            generationID: identity.generationID,
            peerDeviceID: identity.peerDeviceID,
            outcome: outcome)))
    }

    func drainCorrelations(generationID: UInt64) {
        let chats = chatStartedWaiters.filter { $0.key.generationID == generationID }
        for (identity, pending) in chats {
            settleCorrelationFailure(
                kind: .chatStarted,
                identity: identity,
                token: pending.token,
                error: .meshOffline)
        }
        let projects = projectCreatedWaiters.filter { $0.key.generationID == generationID }
        for (identity, pending) in projects {
            settleCorrelationFailure(
                kind: .projectCreated,
                identity: identity,
                token: pending.token,
                error: .meshOffline)
        }
    }
}

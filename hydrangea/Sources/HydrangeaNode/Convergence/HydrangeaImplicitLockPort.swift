import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

/// Phase 4's `ImplicitLockPort` over the lock vocabulary the sessions already use (B5 plan §3.3):
/// `HydrangeaLockManager.acquire`/`release` when this host is the project's lock authority, the
/// lock wire (`hydrangeaLockAcquire`/`hydrangeaLockRelease`) when another host is. No new
/// message, and no new engine concept.
///
/// Each path is held by its own `user@<device>:<path>` holder in the project's lock domain. One
/// holder per path keeps "no waiting" exact: a path another holder has is never queued behind, and
/// cancelling a wait (`releaseAll` on the holder) can never drop a sibling path that was granted.
struct HydrangeaNodeImplicitLockPort: ImplicitLockPort {
    var deviceID: String
    var projectUUID: UUID
    var domain: LockDomain
    var engine: HydrangeaLockManager
    /// The device holding the project's lock authority, when it is not this one.
    var remoteAuthority: @Sendable () async -> String?
    var wireAcquire:
        @Sendable (_ holder: String, _ path: String, _ authority: String,
                   _ onQueued: @escaping @Sendable () -> Void) async
            -> HydrangeaLockDecisionMsg.Outcome?
    var wireRelease:
        @Sendable (_ holder: String, _ authority: String) async -> Bool
    /// How long a local acquire that unexpectedly parks is waited on before it is cancelled.
    var parkTimeout: Duration = .milliseconds(250)

    static func holder(device: String, path: String) -> String { "user@\(device):\(path)" }

    func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome] {
        var result: [String: ImplicitLockOutcome] = [:]
        let authority = await remoteAuthority()
        for path in paths {
            let holder = Self.holder(device: deviceID, path: path)
            if let authority {
                result[path] = await acquireOverWire(holder, path, authority)
            } else {
                result[path] = await acquireLocally(holder, path)
            }
        }
        return result
    }

    func release(paths: [String]) async {
        let authority = await remoteAuthority()
        for path in paths {
            let holder = Self.holder(device: deviceID, path: path)
            if let authority {
                _ = await wireRelease(holder, authority)
            } else {
                await engine.releaseAll(SessionID(rawValue: holder))
            }
        }
    }

    /// The holder this host's own engine knows for `path`: the device of another Mac's implicit
    /// lock, or the session. Nil when another host is the authority (the lock wire's decision
    /// names no holder) or nobody holds it.
    func holder(of path: String) async -> String? {
        guard await remoteAuthority() == nil else { return nil }
        let state = await engine.state(in: domain)
        guard let holder = state.holders.first(where: { $0.paths.contains(path) })?.session.rawValue
        else { return nil }
        // `user@<device>:<path>` names the device; a session is named by its id.
        let prefix = "user@"
        guard holder.hasPrefix(prefix), let colon = holder.firstIndex(of: ":") else { return holder }
        return String(holder[holder.index(holder.startIndex, offsetBy: prefix.count)..<colon])
    }

    private func acquireLocally(_ holder: String, _ path: String) async -> ImplicitLockOutcome {
        let session = SessionID(rawValue: holder)
        if await engine.wouldBlock(session, domain: domain, files: [path]) { return .denied }
        // Between the check and the acquire another holder may have taken the path: the acquire
        // would then wait. It never waits here — cancelled after a moment, the path is denied.
        return await first(of: [
            { Self.outcome(await engine.acquire(session, domain: domain, files: [path])) },
            {
                // Cancelled by the acquire winning: the grant stands, nothing is released.
                do { try await Task.sleep(for: parkTimeout) } catch { return .denied }
                await engine.releaseAll(session)
                return .denied
            },
        ])
    }

    private func acquireOverWire(
        _ holder: String, _ path: String, _ authority: String
    ) async -> ImplicitLockOutcome {
        let queued = QueuedSignal()
        let finished = QueuedSignal()
        let acquire = Task { () -> HydrangeaLockDecisionMsg.Outcome? in
            let outcome = await wireAcquire(holder, path, authority) { queued.fire() }
            finished.fire()
            return outcome
        }
        // Whichever comes first: the answer, or the authority saying the path is taken (queued).
        // The acquire itself is not a child of the race (it only ends when released).
        let answeredFirst = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await finished.wait(); return true }
            group.addTask { await queued.wait(); return false }
            let first = await group.next() ?? true
            group.cancelAll()
            return first
        }
        if answeredFirst {
            switch await acquire.value {
            case .granted?: return .granted
            case nil: return .unavailable
            default: return .denied
            }
        }
        // Queued behind another holder: take the wait back, so nothing grants it later.
        _ = await wireRelease(holder, authority)
        _ = await acquire.value
        return .denied
    }

    private static func outcome(_ outcome: AcquireOutcome) -> ImplicitLockOutcome {
        switch outcome {
        // An update-on-grant that could not run (the holder is no chat) leaves the lock held.
        case .granted, .grantedNeedsReground, .updateConflict: return .granted
        case .cancelled: return .denied
        }
    }

    /// The first of `operations` to finish decides; the others are cancelled.
    private func first(
        of operations: [@Sendable () async -> ImplicitLockOutcome]
    ) async -> ImplicitLockOutcome {
        await withTaskGroup(of: ImplicitLockOutcome.self) { group in
            for operation in operations { group.addTask { await operation() } }
            let winner = await group.next() ?? .unavailable
            group.cancelAll()
            return winner
        }
    }
}

/// A one-shot signal: `wait` returns once `fire` has been called, or the waiting task is cancelled.
final class QueuedSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        lock.lock()
        fired = true
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume()
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if fired || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let continuation = waiter
            waiter = nil
            lock.unlock()
            continuation?.resume()
        }
    }
}

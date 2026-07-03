import Foundation
import NucleicProtocol

// The host-side transport seam (SYNC_PROTOCOL §2 layer cake). Connections use the shared
// `FrameChannel` (NucleicProtocol) so the client, server, and tests share one abstraction;
// only the listener — which accepts connections — is host-only and lives here.

/// Accepts client connections. The LAN implementation advertises Bonjour + listens on TCP.
public protocol SyncListener: AnyObject, Sendable {
    /// Begin listening/advertising and yield each accepted connection.
    func start() throws -> AsyncStream<any FrameChannel>
    func stop()
}

public enum SyncTransportError: Error, Equatable {
    case listenerFailed(String)
    case connectionClosed
}

/// Merges several listeners into one stream of accepted connections. Used when the tailnet
/// transport is active so the LAN path stays available too — the phone prefers LAN when
/// it's reachable (same Wi‑Fi) and falls back to the tailnet. One child's failure doesn't
/// end the merged stream; the healthy transports keep accepting.
public final class CompositeSyncListener: SyncListener, @unchecked Sendable {
    private let listeners: [any SyncListener]
    private var forwardTasks: [Task<Void, Never>] = []
    private var continuation: AsyncStream<any FrameChannel>.Continuation?

    public init(_ listeners: [any SyncListener]) {
        self.listeners = listeners
    }

    public func start() throws -> AsyncStream<any FrameChannel> {
        let (stream, continuation) = AsyncStream<any FrameChannel>.makeStream()
        self.continuation = continuation
        var children: [AsyncStream<any FrameChannel>] = []
        do {
            for listener in listeners { children.append(try listener.start()) }
        } catch {
            // All-or-nothing: a partial start would silently drop a transport the QR
            // advertises. Wind back whatever did start and let the caller surface it.
            for listener in listeners { listener.stop() }
            continuation.finish()
            throw error
        }
        for child in children {
            forwardTasks.append(Task {
                for await connection in child { continuation.yield(connection) }
            })
        }
        return stream
    }

    public func stop() {
        for listener in listeners { listener.stop() }
        for task in forwardTasks { task.cancel() }
        forwardTasks.removeAll()
        continuation?.finish()
    }
}

import Foundation
import HydrangeaProtocol

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ObsidianEventHubInfo: Sendable, Equatable {
    public let port: Int
    public let token: String
    public let protocolVersion: String
    public let bootID: String

    public init(port: Int, token: String, protocolVersion: String, bootID: String) {
        self.port = port; self.token = token; self.protocolVersion = protocolVersion
        self.bootID = bootID
    }

    public static func decode(_ value: JSONValue) throws -> ObsidianEventHubInfo {
        guard let object = value.objectValue,
              let port = object["port"]?.intValue,
              let token = object["token"]?.stringValue,
              let rawProtocol = object["protocol"],
              let bootID = object["bootId"]?.stringValue
        else { throw ObsidianError.transport("Malformed Obsidian event-hub info.") }
        // `nucleic:events:info` reports the protocol as a JSON number; the host carries it as a
        // string because it only ever echoes it back on the socket URL. Requiring a string here
        // failed the decode on every reply, so the event loop never got as far as connecting.
        guard let protocolVersion = rawProtocol.stringValue ?? rawProtocol.intValue.map(String.init)
        else { throw ObsidianError.transport("Malformed Obsidian event-hub info.") }
        return ObsidianEventHubInfo(
            port: port, token: token, protocolVersion: protocolVersion, bootID: bootID)
    }
}

public enum ObsidianEventTrackingDecision: Sendable, Equatable {
    case accept
    case duplicate
    case replay(since: Int64)
    case resyncRequired(ObsidianVaultEvent)
}

/// Pure sequence/boot tracker. Reconnection timing belongs to the manager, and socket mechanics
/// belong to the client; keeping the state transition pure makes gap behavior deterministic in
/// tests and in every future transport.
public struct ObsidianEventSequenceTracker: Sendable, Equatable {
    public private(set) var bootID: String?
    public private(set) var lastSequence: Int64?

    public init(bootID: String? = nil, lastSequence: Int64? = nil) {
        self.bootID = bootID; self.lastSequence = lastSequence
    }

    public mutating func observeBootID(_ current: String) -> ObsidianEventTrackingDecision? {
        defer { bootID = current }
        guard let previous = bootID, previous != current else { return nil }
        lastSequence = nil
        return .resyncRequired(.resyncRequired(previousBootID: previous, currentBootID: current))
    }

    public mutating func inspect(_ event: ObsidianVaultEvent.Envelope) -> ObsidianEventTrackingDecision {
        guard let lastSequence else {
            self.lastSequence = event.seq
            return .accept
        }
        if event.seq <= lastSequence { return .duplicate }
        if event.seq == lastSequence + 1 {
            self.lastSequence = event.seq
            return .accept
        }
        return .replay(since: lastSequence)
    }

    /// Advance after replay has supplied a contiguous range (including the event that exposed the
    /// gap). The manager validates ordering before calling this.
    public mutating func advance(to sequence: Int64) { lastSequence = sequence }
}

public protocol ObsidianEventConnection: AnyObject, Sendable {
    func events() -> AsyncThrowingStream<ObsidianVaultEvent.Envelope, Error>
    func close()
}

public protocol ObsidianEventStreamConnecting: Sendable {
    func connect(info: ObsidianEventHubInfo) async throws -> any ObsidianEventConnection
}

/// One-connection URLSession client. It decodes frames and maintains liveness, but intentionally
/// does not reconnect; the manager owns backoff, replay, and full-resync decisions.
public struct ObsidianURLSessionEventConnector: ObsidianEventStreamConnecting, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    public func connect(info: ObsidianEventHubInfo) async throws -> any ObsidianEventConnection {
        #if canImport(Darwin)
        guard var components = URLComponents(string: "ws://127.0.0.1:\(info.port)/") else {
            throw ObsidianError.transport("Could not construct the Obsidian event URL.")
        }
        // Never include this URL in logging or error text: it contains the bearer token.
        components.queryItems = [
            URLQueryItem(name: "token", value: info.token),
            URLQueryItem(name: "protocol", value: info.protocolVersion),
        ]
        guard let url = components.url else {
            throw ObsidianError.transport("Could not construct the Obsidian event URL.")
        }
        return ObsidianURLSessionEventConnection(url: url, session: session)
        #else
        _ = info
        throw ObsidianError.unsupported("Obsidian event sockets require Darwin URLSession WebSocket support.")
        #endif
    }
}

#if canImport(Darwin)
private final class ObsidianURLSessionEventConnection: ObsidianEventConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let stream: AsyncThrowingStream<ObsidianVaultEvent.Envelope, Error>
    private let continuation: AsyncThrowingStream<ObsidianVaultEvent.Envelope, Error>.Continuation
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    init(url: URL, session: URLSession) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = ObsidianCLI.stdoutLimit
        var captured: AsyncThrowingStream<ObsidianVaultEvent.Envelope, Error>.Continuation!
        stream = AsyncThrowingStream(bufferingPolicy: .bufferingNewest(2_048)) { captured = $0 }
        continuation = captured
        task.resume()
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
        pingTask = Task { [weak self] in await self?.pingLoop() }
    }

    func events() -> AsyncThrowingStream<ObsidianVaultEvent.Envelope, Error> { stream }

    func close() {
        receiveTask?.cancel(); pingTask?.cancel()
        continuation.finish()
        task.cancel(with: .goingAway, reason: nil)
    }

    private func receiveLoop() async {
        let decoder = JSONDecoder()
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .data(let value): data = value
                case .string(let value): data = Data(value.utf8)
                @unknown default: continue
                }
                continuation.yield(try decoder.decode(ObsidianVaultEvent.Envelope.self, from: data))
            } catch {
                if !Task.isCancelled { continuation.finish(throwing: error) }
                return
            }
        }
    }

    private func pingLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled else { return }
            task.sendPing { [weak self] error in
                if error != nil { self?.close() }
            }
        }
    }
}
#endif

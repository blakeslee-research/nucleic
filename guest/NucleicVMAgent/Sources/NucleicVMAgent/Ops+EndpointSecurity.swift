import Foundation
import VMAgentCore
import VMAgentESService

/// The agent's link to the Endpoint Security daemon (`HydrangeaVMAgentES`) over its XPC Mach service.
///
/// The daemon is authoritative about its own state; when it does not answer, the agent says why there
/// is no feed (``ESAgentStatus``). Every call is bounded, so a wedged daemon costs a `ping` at most
/// ``pingWait`` and never hangs the agent.
final class ESLink {
    static let shared = ESLink()

    /// The longest a `ping` waits for the daemon's status when it has no fresh answer.
    static let pingWait: TimeInterval = 1
    /// The longest an `es-events` poll waits for a drain.
    static let drainWait: TimeInterval = 5
    /// How long a daemon answer is reused by `ping` without asking again.
    static let freshFor: TimeInterval = 5

    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var answer: ESAgentStatus.ServiceAnswer?
    private var answeredAt: Date?

    /// The daemon bundle this build carries (`Contents/Helpers/HydrangeaVMAgentES.app`).
    var clientInstalled: Bool {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HydrangeaVMAgentES.app")
        return FileManager.default.fileExists(atPath: helper.path)
    }

    /// The `es` object for a `ping`: a recent daemon answer, else one bounded ask.
    func statusObject() -> [String: Any] {
        let cached: ESAgentStatus.ServiceAnswer? = lock.withLock {
            guard let answeredAt, Date().timeIntervalSince(answeredAt) < Self.freshFor else { return nil }
            return answer
        }
        let service = cached ?? askStatus(wait: Self.pingWait)
        return ESAgentStatus.resolve(clientInstalled: clientInstalled, service: service).object
    }

    /// The `es-events` reply body: the daemon's drain, or (when it cannot answer) the agent's status
    /// with no events and no boot, which turns the host's facets off.
    func drain(afterSeq: UInt64, maxBytes: Int) -> [String: Any] {
        let reply: Data?
        do {
            reply = try call(wait: Self.drainWait) { proxy, done in
                proxy.drain(afterSeq: afterSeq, maxBytes: maxBytes, withReply: done)
            }
        } catch {
            let status = ESAgentStatus.resolve(
                clientInstalled: clientInstalled, service: .unreachable(String(describing: error)))
            remember(.unreachable(String(describing: error)))
            return ESReply.body(status: status, bootID: nil, events: Data(), truncated: false)
        }
        guard let reply, let body = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else {
            let status = ESStatus(
                state: .failed, extensionID: AgentWire.EndpointSecurity.clientBundleIdentifier,
                reason: "the Endpoint Security daemon sent an unreadable drain")
            return ESReply.body(status: status, bootID: nil, events: Data(), truncated: false)
        }
        if let es = body[AgentWire.EndpointSecurity.esKey] as? [String: Any], let status = ESStatus(object: es) {
            remember(.status(status))
        }
        return body
    }

    // MARK: XPC

    private enum LinkError: Error, CustomStringConvertible {
        case timedOut
        case connection(String)
        var description: String {
            switch self {
            case .timedOut: return "no answer in time"
            case .connection(let why): return why
            }
        }
    }

    private func askStatus(wait: TimeInterval) -> ESAgentStatus.ServiceAnswer {
        let result: ESAgentStatus.ServiceAnswer
        do {
            let data = try call(wait: wait) { proxy, done in proxy.status(withReply: done) }
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                let status = ESStatus(object: object)
            {
                result = .status(status)
            } else {
                result = .unreachable("an unreadable status")
            }
        } catch {
            result = .unreachable(String(describing: error))
        }
        remember(result)
        return result
    }

    private func remember(_ result: ESAgentStatus.ServiceAnswer) {
        lock.withLock {
            answer = result
            answeredAt = Date()
        }
    }

    /// One bounded round trip on the shared connection. The connection is made on first use and
    /// dropped when it is invalidated (the daemon is absent or refused this peer).
    private func call(
        wait: TimeInterval, _ body: (ESServiceProtocol, @escaping (Data) -> Void) -> Void
    ) throws -> Data {
        let connection = currentConnection()
        let done = DispatchSemaphore(value: 0)
        let box = ReplyBox()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            box.set(.failure(LinkError.connection((error as NSError).localizedDescription)))
            done.signal()
        }
        guard let service = proxy as? ESServiceProtocol else {
            throw LinkError.connection("the XPC proxy has the wrong interface")
        }
        body(service) { data in
            box.set(.success(data))
            done.signal()
        }
        guard done.wait(timeout: .now() + wait) == .success else { throw LinkError.timedOut }
        return try box.get()
    }

    private func currentConnection() -> NSXPCConnection {
        lock.withLock {
            if let connection { return connection }
            let made = NSXPCConnection(
                machServiceName: AgentWire.EndpointSecurity.machServiceName, options: .privileged)
            made.remoteObjectInterface = NSXPCInterface(with: ESServiceProtocol.self)
            // Talk only to the real daemon.
            made.setCodeSigningRequirement(
                ESServicePolicy.requirement(
                    identifier: AgentWire.EndpointSecurity.clientBundleIdentifier, teamID: currentProcessTeamID()))
            made.invalidationHandler = { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    if self.connection === made { self.connection = nil }
                }
            }
            made.resume()
            connection = made
            return made
        }
    }

    private final class ReplyBox {
        private let lock = NSLock()
        private var result: Result<Data, Error>?
        func set(_ value: Result<Data, Error>) {
            lock.withLock { if result == nil { result = value } }
        }
        func get() throws -> Data {
            guard let result = lock.withLock({ result }) else { throw LinkError.timedOut }
            return try result.get()
        }
    }
}

extension ConnectionHandler {
    /// `es-events` (agent wire v4): one drain of the Endpoint Security daemon's ring past `afterSeq`.
    func opESEvents(_ request: [String: Any]) -> [String: Any] {
        let (afterSeq, maxBytes) = ESReply.request(request)
        return AgentReply.ok(ESLink.shared.drain(afterSeq: afterSeq, maxBytes: maxBytes))
    }
}

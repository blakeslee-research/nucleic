import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer

/// The slice-1 control API, `hydrangead-control/v0`, kept for one release behind
/// `control.legacyV0` (off by default) on `control-v0.sock`; ``HydrangeadControlEndpoint`` (v1) is
/// the control socket. JSON over HTTP, unversioned on the wire, no fixtures, and filesystem auth
/// only: the socket is 0600 inside the runtime directory and has no peer-credential check, so only
/// the daemon's user reaches it.
///
/// | Route | Body | Answer |
/// |---|---|---|
/// | `GET /v0/status` | — | `{api, host, rung, activeLeases, plugins}` |
/// | `GET /v0/check` | — | the `--check` text |
/// | `POST /v0/leases` | `{sessionID, backend, placement?: "host"}` | `{lease, socketPath}` |
/// | `POST /v0/leases/release` | `{token}` | `{released}` |
/// | `GET /v0/approvals` | — | `{approvals: [ApprovalRequest]}` |
/// | `POST /v0/approvals/resolve` | `{id, decision: "allow"\|"deny", reason?, responder?}` | `{outcome}` |
public final class HydrangeadControlServer: @unchecked Sendable {
    public static let api = "hydrangead-control/v0"

    private weak var daemon: HydrangeadDaemon?
    private var listener: ControlSocketServer?
    private let lock = NSLock()

    init(daemon: HydrangeadDaemon) {
        self.daemon = daemon
    }

    func start(path: String) async throws {
        let listener = ControlSocketServer(policy: .approval) { [weak self] request, writer in
            guard let self else {
                await writer.finish(close: true)
                return
            }
            await self.serve(request, writer: writer)
        }
        lock.withLock { self.listener = listener }
        _ = try await listener.startUnix(path: path)
    }

    func stop() {
        lock.withLock { listener }?.stop()
    }

    struct Reply {
        var status: Int = 200
        var reason: String = "OK"
        var contentType: String = "application/json"
        var body: Data

        static func json(_ value: JSONValue, status: Int = 200, reason: String = "OK") -> Reply {
            Reply(status: status, reason: reason, body: Data(value.canonicalString().utf8))
        }

        static func error(_ message: String, status: Int, reason: String) -> Reply {
            .json(.object(["error": .string(message)]), status: status, reason: reason)
        }
    }

    private func serve(_ request: ControlSocketRequest, writer: ControlSocketResponseWriter) async {
        let body = (try? await request.body.collect()) ?? Data()
        let reply = await route(method: request.method, path: request.path, body: body)
        try? await writer.writeHead(
            status: reply.status, reason: reply.reason,
            headers: [
                ("Content-Type", reply.contentType), ("Content-Length", String(reply.body.count)),
                ("Connection", "keep-alive"),
            ])
        try? await writer.writeBody(reply.body)
        await writer.finish(close: request.requestsConnectionClose)
    }

    func route(method: String, path: String, body: Data) async -> Reply {
        guard let daemon else { return .error("the daemon is stopping", status: 503, reason: "Unavailable") }
        let message = try? JSONValue(parsing: body)
        switch (method, path) {
        case ("GET", "/v0/status"):
            let report = await daemon.check()
            return .json(
                .object([
                    "api": .string(Self.api),
                    "host": .string(daemon.configuration.hostName),
                    "rung": .string(report.ladder.chosen),
                    "activeLeases": .number(Double(await daemon.toolServer.activeLeaseCount)),
                    "plugins": .object(
                        Dictionary(
                            uniqueKeysWithValues: report.plugins.map { id, availability in
                                switch availability {
                                case .installed: return (id.rawValue, JSONValue.string("installed"))
                                case .notInstalled(let reason): return (id.rawValue, .string(reason))
                                }
                            })),
                ]))
        case ("GET", "/v0/check"):
            let text = await daemon.check().rendered()
            return Reply(contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
        case ("POST", "/v0/leases"):
            guard let session = message?["sessionID"]?.stringValue, !session.isEmpty,
                let backendName = message?["backend"]?.stringValue,
                let backend = BackendID(rawValue: backendName)
            else { return .error("sessionID and a known backend are required", status: 400, reason: "Bad Request") }
            guard (message?["placement"]?.stringValue ?? "host") == "host" else {
                return .error("only host placements are served on this rung", status: 400, reason: "Bad Request")
            }
            do {
                let lease = try await daemon.leaseForClient(
                    session: SessionID(rawValue: session), backend: backend)
                return .json(
                    .object([
                        "lease": ToolEndpointLeaseCoding.encode(lease),
                        "socketPath": .string(daemon.configuration.toolSocketPath),
                    ]))
            } catch {
                return .error(String(describing: error), status: 503, reason: "Unavailable")
            }
        case ("POST", "/v0/leases/release"):
            guard let token = message?["token"]?.stringValue else {
                return .error("token is required", status: 400, reason: "Bad Request")
            }
            return .json(.object(["released": .bool(await daemon.releaseClientLease(token: token))]))
        case ("GET", "/v0/approvals"):
            let requests = await daemon.brokers.outstanding()
            let encoded = (try? JSONValue(parsing: JSONEncoder().encode(requests))) ?? .array([])
            return .json(.object(["approvals": encoded]))
        case ("POST", "/v0/approvals/resolve"):
            guard let id = message?["id"]?.stringValue,
                let decision = Self.decision(from: message)
            else {
                return .error("id and decision (allow|deny) are required", status: 400, reason: "Bad Request")
            }
            let responder = message?["responder"]?.stringValue ?? "hydrangead-control"
            let outcome = await daemon.brokers.resolve(
                ApprovalID(rawValue: id), decision, by: responder)
            let text: String
            switch outcome {
            case .resolved: text = "resolved"
            case .alreadyResolved: text = "alreadyResolved"
            case .unknownID: text = "unknownID"
            }
            return .json(.object(["outcome": .string(text)]))
        default:
            return .error("no route \(method) \(path)", status: 404, reason: "Not Found")
        }
    }

    static func decision(from message: JSONValue?) -> Decision? {
        switch message?["decision"]?.stringValue {
        case "allow": return .allow(updatedInput: message?["updatedInput"])
        case "deny": return .deny(reason: message?["reason"]?.stringValue)
        default: return nil
        }
    }
}

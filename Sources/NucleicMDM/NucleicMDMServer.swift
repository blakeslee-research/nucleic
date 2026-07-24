#if canImport(Network)
import Foundation
import Network
import X509

/// The host-side MDM HTTPS listener (docs/MACOS_VM_MDM.md §4). Speaks the two MDM channels the guest
/// needs — `/checkin` (Authenticate / TokenUpdate / CheckOut) and `/server` (the Idle → command →
/// Acknowledged poll loop) — over TLS terminated with the CA-issued server identity. **No APNs:**
/// commands are drained by the device's own poll after `TokenUpdate` (Mode A) or after a vsock nudge
/// (Mode B). This whole file is Darwin-only (Network.framework); the rest of `NucleicMDM` compiles on
/// Linux without it.
///
/// The server is deliberately tiny and single-device (§2.5): one `MDMCommandQueue`, one issued device
/// identity, connection-per-request HTTP/1.1. It is reachable only over loopback + the vmnet gateway
/// address, and authenticates the device by the `Mdm-Signature` header chained to the local CA.
public actor NucleicMDMServer {
    public let config: MDMConfiguration
    private let ca: MDMCertificateAuthority
    private let deviceIdentity: MDMDeviceIdentity
    public let queue: MDMCommandQueue

    /// When true, a request whose `Mdm-Signature` fails CMS verification is rejected (403). Default
    /// false while the signature path is validated on hardware (§8): mdmclient always *sends* the
    /// header when `SignMessage=true`, but the detached-CMS shape is interop-sensitive, so we log a
    /// verification failure rather than brick enrollment before the spike confirms it.
    public var requireValidSignature: Bool

    private var listener: NWListener?
    private var boundPort: UInt16 = 0

    /// Observability hook — every protocol exchange (method, path, message type, queue action) is
    /// handed to this for the spike/log. Runs off-actor.
    public typealias LogSink = @Sendable (String) -> Void
    private let log: LogSink

    public init(
        config: MDMConfiguration,
        ca: MDMCertificateAuthority,
        deviceIdentity: MDMDeviceIdentity,
        queue: MDMCommandQueue = MDMCommandQueue(),
        requireValidSignature: Bool = false,
        log: @escaping LogSink = { _ in }
    ) {
        self.config = config
        self.ca = ca
        self.deviceIdentity = deviceIdentity
        self.queue = queue
        self.requireValidSignature = requireValidSignature
        self.log = log
    }

    public enum ServerError: Error, CustomStringConvertible {
        case bindFailed(String)
        public var description: String {
            if case .bindFailed(let s) = self { return "MDM server bind failed: \(s)" }
            return ""
        }
    }

    /// Start listening on `host` (loopback or the vmnet gateway address) at `config.port`. Returns the
    /// bound port. The server TLS cert is issued on demand for `config.serverDNSName` (+ the host IP as
    /// an IP SAN when given), which the guest pins to the gateway in `/etc/hosts`.
    @discardableResult
    public func start(host: String = "127.0.0.1", ipSANs: [String] = []) async throws -> UInt16 {
        let server = try ca.issueServerCertificate(
            dnsName: config.serverDNSName, ipSANs: ipSANs)
        let identity = try MDMTLSIdentity.serverIdentity(
            certificate: server.certificate, privateKey: server.privateKey)

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, identity)
        // mdmclient speaks TLS 1.2+; leave the framework defaults (which negotiate 1.2/1.3).
        let params = NWParameters(tls: tlsOptions)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(config.port))!)

        let listener: NWListener
        do { listener = try NWListener(using: params) } catch {
            throw ServerError.bindFailed("\(error)")
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: .global(qos: .userInitiated))
            Task { await self.serve(connection) }
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = ResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.claim() { cont.resume() }
                case .waiting(let e): if once.claim() { cont.resume(throwing: e) }
                case .failed(let e): if once.claim() { cont.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
        self.listener = listener
        self.boundPort = listener.port?.rawValue ?? UInt16(config.port)
        log("MDM server listening on \(host):\(boundPort) (TLS, CN=\(config.serverDNSName))")
        return boundPort
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func serve(_ connection: NWConnection) async {
        var buffer = Data()
        // HTTP/1.1 keep-alive: mdmclient reuses the connection across the whole poll loop.
        while true {
            guard let request = await nextRequest(connection, buffer: &buffer) else { break }
            let response = await route(request)
            guard await send(response, on: connection) else { break }
        }
        connection.cancel()
    }

    private func route(_ request: HTTPRequest) async -> HTTPResponse {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        // Every request is logged before it is interpreted. Whether the guest reached the listener at
        // all is the first thing a failed enrollment needs to establish, and it is not recoverable
        // from a per-message log that only fires once parsing succeeds.
        log("\(request.method) \(path) (\(request.body.count) byte body)")
        // Verify the device signature (best-effort unless strict). PUT/POST bodies only.
        if !request.body.isEmpty {
            let verified = await verifySignature(request)
            if requireValidSignature && !verified {
                log("REJECT \(request.method) \(path): Mdm-Signature invalid")
                return .status(403, "Forbidden")
            }
        }
        switch path {
        case "/checkin": return await handleCheckIn(request)
        case "/server": return await handleCommand(request)
        default:
            log("404 \(request.method) \(path)")
            return .status(404, "Not Found")
        }
    }

    private func handleCheckIn(_ request: HTTPRequest) async -> HTTPResponse {
        let message: MDMCheckInMessage
        do { message = try MDMCheckInMessage.parse(request.body) } catch {
            // A 400 here is fatal to enrollment, so the body that caused it must be recoverable —
            // an unsupported MessageType and a malformed plist need opposite fixes.
            log("400 /checkin: \(error); body: \(Self.bodyPreview(request.body))")
            return .status(400, "Bad Request")
        }
        switch message {
        case .authenticate(let udid, _):
            log("check-in Authenticate udid=\(shortID(udid))")
        case .tokenUpdate(let udid, _, _):
            // The pivot: after acking TokenUpdate the device polls /server and drains the queue.
            let pending = await queue.pendingCount
            log("check-in TokenUpdate udid=\(shortID(udid)) — \(pending) command(s) queued to drain")
        case .checkOut(let udid):
            log("check-in CheckOut udid=\(shortID(udid))")
        case .other(let type, let udid):
            // Acked, not rejected — a 400 here aborts enrollment (finding 8).
            log("check-in \(type) udid=\(shortID(udid)) — acked (unmodeled type)")
        }
        // MDM check-in acks are an empty 200.
        return .empty
    }

    private func handleCommand(_ request: HTTPRequest) async -> HTTPResponse {
        let report: MDMCommandStatusReport
        do { report = try MDMCommandStatusReport.parse(request.body) } catch {
            log("400 /server: \(error); body: \(Self.bodyPreview(request.body))")
            return .status(400, "Bad Request")
        }
        if let summary = report.errorSummary {
            log("command \(report.status) uuid=\(report.commandUUID ?? "-"): \(summary)")
        } else {
            log("command \(report.status) uuid=\(report.commandUUID ?? "-")")
        }
        guard let next = await queue.next(afterReport: report) else {
            // Empty 200 ends the poll loop.
            return .empty
        }
        guard let body = try? next.plist() else { return .status(500, "Internal Server Error") }
        log("→ deliver \(next.requestType) uuid=\(next.uuid)")
        return HTTPResponse(status: 200, statusText: "OK", contentType: "application/xml", body: body)
    }

    /// Verify the detached `Mdm-Signature` CMS over the request body against the local CA. Returns
    /// true when valid (or when there is no signature to check — the caller decides strictness).
    private func verifySignature(_ request: HTTPRequest) async -> Bool {
        guard let header = request.headers["mdm-signature"], let sig = Data(base64Encoded: header)
        else { return false }
        return await MDMSignatureVerifier.verify(
            body: request.body, detachedCMS: Array(sig), ca: ca)
    }

    // MARK: - Minimal HTTP/1.1

    struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]  // lowercased keys
        let body: Data
    }

    struct HTTPResponse: Sendable {
        let status: Int
        let statusText: String
        let contentType: String?
        let body: Data
        static let empty = HTTPResponse(status: 200, statusText: "OK", contentType: nil, body: Data())
        static func status(_ code: Int, _ text: String) -> HTTPResponse {
            HTTPResponse(status: code, statusText: text, contentType: nil, body: Data())
        }
    }

    static let maxRequestBytes = 8 * 1024 * 1024

    private func nextRequest(_ conn: NWConnection, buffer: inout Data) async -> HTTPRequest? {
        while true {
            if let request = Self.parseRequest(from: &buffer) { return request }
            if buffer.count > Self.maxRequestBytes { return nil }
            guard let chunk = await receive(on: conn) else { return nil }
            buffer.append(chunk)
        }
    }

    static func parseRequest(from buffer: inout Data) -> HTTPRequest? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        let bodyStart = headerEnd.upperBound
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= contentLength else {
            return nil
        }
        let body = buffer.subdata(in: bodyStart..<buffer.index(bodyStart, offsetBy: contentLength))
        buffer.removeSubrange(buffer.startIndex..<buffer.index(bodyStart, offsetBy: contentLength))
        return HTTPRequest(
            method: String(parts[0]), path: String(parts[1]), headers: headers, body: body)
    }

    private func receive(on conn: NWConnection) async -> Data? {
        await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
                if let data, !data.isEmpty { cont.resume(returning: data) }
                else if isComplete || error != nil { cont.resume(returning: nil) }
                else { cont.resume(returning: Data()) }
            }
        }
    }

    private func send(_ response: HTTPResponse, on conn: NWConnection) async -> Bool {
        var head = "HTTP/1.1 \(response.status) \(response.statusText)\r\n"
        if let contentType = response.contentType { head += "Content-Type: \(contentType)\r\n" }
        head += "Content-Length: \(response.body.count)\r\nConnection: keep-alive\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(response.body)
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            conn.send(content: payload, completion: .contentProcessed { error in
                cont.resume(returning: error == nil)
            })
        }
    }

    private func shortID(_ udid: String) -> String { String(udid.prefix(8)) }

    /// A single-line, bounded rendering of a request body for the failure log. XML plists (what
    /// `mdmclient` sends) read directly; anything else is hex so a wrong content type is still legible.
    /// Bounded because a body can be megabytes and this lands in a transcript kept beside the base.
    static func bodyPreview(_ body: Data, limit: Int = 400) -> String {
        guard !body.isEmpty else { return "<empty>" }
        let head = body.prefix(limit)
        if let text = String(data: head, encoding: .utf8) {
            let flattened = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if !flattened.isEmpty {
                return flattened + (body.count > limit ? "… (\(body.count) bytes)" : "")
            }
        }
        return head.map { String(format: "%02x", $0) }.joined()
            + (body.count > limit ? "… (\(body.count) bytes)" : "")
    }
}

/// Resume-once guard for the listener state callback.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
#endif

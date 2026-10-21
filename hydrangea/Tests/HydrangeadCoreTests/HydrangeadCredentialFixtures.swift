import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces
import Testing

@testable import HydrangeadCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Shared pieces of the credential and login tests: provider token responses, a scripted
/// transport, a clock, and a loopback token server for the real `URLSession` transport.
enum CredentialFixtures {
    static func temporaryDirectory(_ label: String = "hyd-cred") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString.prefix(8).lowercased())")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A container placement, for the runs whose environment is asked for in one.
    static var containerPlacement: WorkspacePlacement {
        .container(
            ContainerSpec(
                name: "c", image: "i", mounts: [], workdir: "/", env: [:], idleTimeout: 1,
                agentHomeStaging: "/s", agentHomeWritable: "/h"))
    }

    static func provider(_ name: String) throws -> HydrangeadLoginProvider {
        try #require(HydrangeadLoginProvider.linked.first { $0.name == name })
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// An unsigned JWT carrying `claims`.
    static func jwt(_ claims: [String: Any]) -> String {
        let header = base64URL(Data(#"{"alg":"none"}"#.utf8))
        let payload = base64URL((try? JSONSerialization.data(withJSONObject: claims)) ?? Data())
        return "\(header).\(payload).sig"
    }

    /// A token-endpoint response every provider's decoder accepts: the access token (a JWT with the
    /// plan claim, which is where Codex reads its plan), an id token, the refresh token unless
    /// `refresh` is nil, and a lifetime.
    static func tokenResponse(
        access: String, refresh: String?, expiresIn: Int = 3600
    ) -> Data {
        var body: [String: Any] = [
            "access_token": access,
            "id_token": jwt([
                "sub": "user-1", "email": "person@example.com",
                "https://api.openai.com/auth": ["chatgpt_account_id": "acct_1"],
            ]),
            "expires_in": expiresIn,
            "token_type": "Bearer",
        ]
        if let refresh { body["refresh_token"] = refresh }
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    /// The access token a provider's decoder keeps verbatim. Codex reads its plan from the access
    /// token's claims, so a Codex fixture's token is a JWT.
    static func accessToken(_ provider: String, _ label: String) -> String {
        provider == "codex" ? jwt(["chatgpt_plan_type": "Pro", "label": label]) : "access-\(label)"
    }

    /// A stored login in the provider's own file format, made by the plugin's own decoder.
    static func login(
        _ provider: HydrangeadLoginProvider, access: String, refresh: String, at moment: Date,
        expiresIn: Int = 3600
    ) throws -> String {
        let body = tokenResponse(
            access: accessToken(provider.name, access), refresh: refresh, expiresIn: expiresIn)
        return try #require(provider.flow.decodeExchange(body, now: moment))
    }

    /// Store a login and mark it signed in at `moment`.
    static func seed(
        _ store: HydrangeadCredentialStore, _ provider: HydrangeadLoginProvider,
        access: String = "0", refresh: String = "refresh-0", at moment: Date = Date(),
        expiresIn: Int = 3600
    ) throws {
        try store.write(
            login(provider, access: access, refresh: refresh, at: moment, expiresIn: expiresIn),
            kind: provider.kind)
        try store.setStatus(
            .init(state: .signedIn, refreshedAt: moment.timeIntervalSince1970), kind: provider.kind)
    }
}

/// A clock a test moves by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date()) { current = start }

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// A transport that answers from a script and records what it was sent.
final class ScriptedTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var script: [(status: Int, body: Data)]
    private var sent: [URLRequest] = []
    private let delayNanoseconds: UInt64

    init(_ script: [(status: Int, body: Data)] = [], delayNanoseconds: UInt64 = 0) {
        self.script = script
        self.delayNanoseconds = delayNanoseconds
    }

    var requests: [URLRequest] { lock.withLock { sent } }

    func enqueue(_ status: Int, _ body: Data) { lock.withLock { script.append((status, body)) } }

    /// The body of the `index`th request, as text.
    func body(_ index: Int) -> String {
        String(decoding: requests[index].httpBody ?? Data(), as: UTF8.self)
    }

    var transport: AgentLoginTransport {
        { [self] request in
            if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
            let answer: (status: Int, body: Data)? = lock.withLock {
                sent.append(request)
                return script.isEmpty ? nil : script.removeFirst()
            }
            guard let answer else { throw URLError(.cannotConnectToHost) }
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "http://invalid")!, statusCode: answer.status,
                httpVersion: "HTTP/1.1", headerFields: nil)!
            return (answer.body, response)
        }
    }
}

/// A one-thread HTTP/1.1 server on a loopback port: the stand-in token endpoint the real
/// `URLSession` transport talks to. Each connection carries one request.
final class FakeTokenServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: String
    }

    typealias Responder = @Sendable (Request) -> (status: Int, body: String)

    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var seen: [Request] = []
    private var stopped = false
    private let responder: Responder

    var origin: String { "http://127.0.0.1:\(port)" }
    var requests: [Request] { lock.withLock { seen } }

    init(_ responder: @escaping Responder) throws {
        self.responder = responder
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let descriptor = socket(AF_INET, streamType, 0)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 16) == 0 else {
            close(descriptor)
            throw CocoaError(.fileReadUnknown)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    func stop() {
        let already = lock.withLock { () -> Bool in
            defer { stopped = true }
            return stopped
        }
        guard !already else { return }
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
    }

    private func serve() {
        while true {
            let connection = accept(listener, nil, nil)
            if connection < 0 { return }
            handle(connection)
            close(connection)
        }
    }

    private func handle(_ connection: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var headerEnd: Range<Data.Index>?
        var contentLength = 0
        while true {
            let count = read(connection, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
            if headerEnd == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = range
                let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                    contentLength = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
                }
            }
            if let headerEnd, data.count - headerEnd.upperBound >= contentLength { break }
        }
        guard let headerEnd else { return }
        let head = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.split(separator: "\r\n", omittingEmptySubsequences: false).map(String.init)
        let requestLine = lines.removeFirst().split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Request(
            method: requestLine.first.map(String.init) ?? "", path: requestLine.dropFirst().first.map(String.init) ?? "",
            headers: headers, body: String(decoding: data[headerEnd.upperBound...], as: UTF8.self))
        lock.withLock { seen.append(request) }
        let answer = responder(request)
        let payload = Data(answer.body.utf8)
        let response =
            "HTTP/1.1 \(answer.status) X\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var out = Data(response.utf8)
        out.append(payload)
        out.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = write(connection, bytes.baseAddress! + offset, bytes.count - offset)
                if written <= 0 { return }
                offset += written
            }
        }
    }
}

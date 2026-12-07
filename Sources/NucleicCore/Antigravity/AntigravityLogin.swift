import Foundation
import HydrangeaPluginACP

#if canImport(Network)
import Network

/// Signs `agy` in to Google (and out) from a short-lived container, with one click and no code to
/// paste. See `AntigravitySignIn.swift` for what Nucleic does and, deliberately, does not do.
///
/// Sign-in:
/// 1. A login container (default image, only the store's directories mounted, no control socket)
///    runs the unmodified `agy acp` with `HOME` = the store, `DISPLAY` set (so `agy` offers its
///    browser sign-in: Nucleic opens a browser for it on the Mac) and the `xdg-open` stand-in first
///    on `PATH`.
/// 2. As `agy`'s ACP client, Nucleic sends `initialize` then `authenticate(oauth-personal)`.
/// 3. `agy` calls `xdg-open <Google URL>`; the stand-in records it. Nucleic checks it
///    (``AntigravitySignInURL``), listens on the Mac's `127.0.0.1:<redirect port>`, and opens it.
/// 4. The browser's redirect hits that listener; each connection is relayed into the container
///    (``AntigravityCallbackBridge``) to `agy`'s own listener. `agy` exchanges the code and writes
///    its token into the store, then answers `authenticate`.
/// 5. The container is removed.
public actor AntigravityLoginCoordinator {
    public enum Outcome: Sendable, Equatable {
        case signedIn
        case signedOut
        case failed(String)
    }

    static let containerName = "nucleic-antigravity-login" + ContainerManager.channelSuffix
    /// How long the user has to finish in the browser.
    static let signInTimeout: Duration = .seconds(300)

    private let manager: ContainerManager
    private let store: AntigravitySignInStore
    private let openURL: @Sendable (URL) async -> Bool

    public init(
        manager: ContainerManager, store: AntigravitySignInStore = .standard,
        openURL: @escaping @Sendable (URL) async -> Bool
    ) {
        self.manager = manager
        self.store = store
        self.openURL = openURL
    }

    // MARK: - Sign in

    public func signIn() async -> Outcome {
        do {
            try store.prepare()
            try? FileManager.default.removeItem(atPath: store.openRequestPath)
            let session = try await startAgent()
            defer { Task { await self.finish(session) } }

            _ = try await session.rpc.request("initialize", params: Self.initializeParams)
            // `authenticate` stays pending while the user is in the browser; the URL arrives
            // meanwhile through the stand-in. The request only ends when agy answers or the
            // connection closes (`finish`, or the timeout below), never by task cancellation.
            let authenticationEnded = LockedFlag()
            let authentication = Task { [rpc = session.rpc] () throws -> JSONValue in
                defer { authenticationEnded.set() }
                return try await rpc.request(
                    "authenticate", params: .object(["methodId": .string("oauth-personal")]))
            }

            guard let url = await waitForOpenRequest(unless: authenticationEnded) else {
                if authenticationEnded.value, let failure = await failureMessage(of: authentication) {
                    return .failed(failure)
                }
                return .failed("Antigravity didn't start its Google sign-in.")
            }
            guard let port = AntigravitySignInURL.callbackPort(forAuthorizationURL: url) else {
                return .failed("Antigravity asked to open an unexpected sign-in address, so Nucleic didn't open it.")
            }
            guard let relay = AntigravityCallbackRelay.start(port: port, manager: manager, container: Self.containerName) else {
                return .failed("Couldn't listen on localhost:\(port) for the Google sign-in callback. Is another sign-in running?")
            }
            defer { relay.stop() }
            guard await openURL(url) else { return .failed("Couldn't open your browser for the Google sign-in.") }

            switch await result(of: authentication, closing: session.rpc, after: Self.signInTimeout) {
            case .success:
                return store.isSignedIn
                    ? .signedIn : .failed("Antigravity finished sign-in but didn't store a login.")
            case .failure(let message):
                return .failed(message)
            }
        } catch {
            return .failed("Antigravity sign-in failed: \(Self.describe(error))")
        }
    }

    // MARK: - Sign out

    /// `agy`'s own ACP `logout` against the store: it signs out and deletes its token.
    public func signOut() async -> Outcome {
        guard store.isSignedIn else { return .signedOut }
        do {
            try store.prepare()
            let session = try await startAgent()
            defer { Task { await self.finish(session) } }
            _ = try await session.rpc.request("initialize", params: Self.initializeParams)
            _ = try await session.rpc.request("logout", params: .object([:]))
            return store.isSignedIn ? .failed("Antigravity is still signed in.") : .signedOut
        } catch {
            return .failed("Antigravity sign-out failed: \(Self.describe(error))")
        }
    }

    // MARK: - Usage

    public enum UsageError: Error, Equatable {
        /// No stored sign-in to ask about (an API-key setup has no plan quota).
        case notSignedIn
        /// `agy usage` failed or printed nothing this parser can read.
        case unreadable(String)
    }

    /// The plan's Gemini quota, from `agy usage --json`, agy's own quota subcommand, run in the login
    /// container against the store. Nucleic reads what agy prints; it never calls Google's quota
    /// service. The container is left on its idle timer so hourly polls don't recreate it.
    public func usage() async -> Result<AntigravityUsage, UsageError> {
        guard store.isSignedIn else { return .failure(.notSignedIn) }
        do {
            try await bringUp()
            var env = Self.agentEnvironment(store: store)
            env["DISPLAY"] = nil
            env["BROWSER"] = nil
            let handle = try await runInContainer(["agy", "usage", "--json"], env: env)
            handle.closeStdin()
            var output = Data()
            for try await line in handle.stdoutLines {
                output.append(line)
                output.append(0x0A)
            }
            let status = await handle.wait()
            await manager.finished(name: Self.containerName)
            guard status == 0 else { return .failure(.unreadable("agy usage exited \(status)")) }
            guard let usage = AntigravityUsage.parse(output) else {
                return .failure(.unreadable("agy usage printed no Gemini quota this build can read"))
            }
            return .success(usage)
        } catch {
            return .failure(.unreadable(Self.describe(error)))
        }
    }

    // MARK: - The login container

    private struct AgentSession {
        let handle: any ProcessHandle
        let rpc: JSONRPCConnection
    }

    /// The same `initialize` the Antigravity sessions send, under Nucleic's real client name (Google
    /// gates some models on the ACP client's identity, so never another client's).
    static let initializeParams: JSONValue = ACPProtocol.initializeParams(
        clientName: "Nucleic", clientVersion: ACPBackend.Configuration().clientVersion)

    func spec() -> ContainerSpec {
        ContainerSpec(
            name: Self.containerName,
            image: ProjectSandbox.defaultImage,
            // The store's own folders, at their host paths: agy's home (where it writes its token,
            // logs and caches) and the stand-in plus its request folder.
            mounts: [
                .init(host: store.home, container: store.home, readOnly: false),
                .init(host: store.binDirectory, container: store.binDirectory, readOnly: true),
                .init(host: store.openRequestDirectory, container: store.openRequestDirectory, readOnly: false),
            ],
            workdir: store.home,
            env: [:],
            idleTimeout: 600,
            agentHomeStaging: "",
            agentHomeWritable: "",
            role: .scratchContainer,
            relayedSockets: [])
    }

    static func agentEnvironment(store: AntigravitySignInStore) -> [String: String] {
        [
            "HOME": store.home,
            // agy offers its browser sign-in only when it believes a browser can be opened; Nucleic
            // opens one on the Mac for it (the stand-in below).
            "DISPLAY": ":0",
            "BROWSER": (store.binDirectory as NSString).appendingPathComponent("xdg-open"),
            "PATH": store.binDirectory + ":/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        ]
    }

    public enum BringUpError: Error, Equatable {
        /// A store folder the box would mount is not a real directory (a link, or another kind).
        case unsafeMountSource(String)
    }

    /// The one place the login box is started. Its mounts are Nucleic's own store folders under the
    /// data root, never a project path; sessions mount only the innermost token folder, so no agent
    /// can swap a folder this box mounts. That is checked, not assumed: each mount source must be a
    /// real directory by `lstat` (no link) directly before the start, or the box is not started.
    private func bringUp() async throws {
        try store.prepare()
        for mount in spec().mounts {
            var info = stat()
            guard lstat(mount.host, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw BringUpError.unsafeMountSource(mount.host)
            }
        }
        _ = try await manager.ensureRunning(spec())
    }

    /// The one exec into the login box. `env` is built here from `agentEnvironment` (HOME, PATH and,
    /// for sign-in, DISPLAY and BROWSER): never a session spec's env and never a credential variable.
    private func runInContainer(_ argv: [String], env: [String: String]) async throws -> any ProcessHandle {
        try await manager.exec(
            name: Self.containerName, workdir: store.home, env: env, argv: argv,
            uid: Int(getuid()), gid: Int(getgid()))
    }

    private func startAgent() async throws -> AgentSession {
        try await bringUp()
        let handle = try await runInContainer(["agy", "acp"], env: Self.agentEnvironment(store: store))
        let rpc = JSONRPCConnection(handle: handle, includeVersionHeader: true)
        // agy sends nothing that needs answering during sign-in; refuse anything it asks.
        await rpc.start { [rpc] request in
            try? await rpc.replyError(to: request.id, code: -32601, message: "Not supported during sign-in")
        }
        return AgentSession(handle: handle, rpc: rpc)
    }

    private func finish(_ session: AgentSession) async {
        await session.rpc.close()
        session.handle.closeStdin()
        session.handle.sendSignal(SIGTERM)
        _ = await session.handle.wait()
        // Stops and deletes the throwaway box and clears the manager's bookkeeping for it.
        await manager.removeAgentContainer(name: Self.containerName)
        try? FileManager.default.removeItem(atPath: store.openRequestPath)
    }

    // MARK: - Waiting

    /// Poll for the stand-in's request until it appears, `authentication` has ended, or a minute
    /// passes (agy calls `xdg-open` within moments of `authenticate`).
    private func waitForOpenRequest(unless authenticationEnded: LockedFlag) async -> URL? {
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOfFile: store.openRequestPath, encoding: .utf8),
                let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                try? FileManager.default.removeItem(atPath: store.openRequestPath)
                return url
            }
            if authenticationEnded.value { return nil }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    private enum AuthResult { case success, failure(String) }

    /// Await agy's answer to `authenticate`. After `timeout` the connection is closed, which fails
    /// the pending request (`JSONRPCConnection.close`), and that is reported as a timeout.
    private func result(
        of task: Task<JSONValue, Error>, closing rpc: JSONRPCConnection, after timeout: Duration
    ) async -> AuthResult {
        let timedOut = LockedFlag()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            timedOut.set()
            await rpc.close()
        }
        defer { timer.cancel() }
        do {
            _ = try await task.value
            return .success
        } catch {
            return timedOut.value
                ? .failure("The Google sign-in timed out. Try again.") : .failure(Self.describe(error))
        }
    }

    private func failureMessage(of task: Task<JSONValue, Error>) async -> String? {
        do {
            _ = try await task.value
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    static func describe(_ error: Error) -> String {
        if case JSONRPCConnection.RPCError.server(_, let message, _) = error, !message.isEmpty { return message }
        if case JSONRPCConnection.RPCError.connectionClosed = error { return "Antigravity exited unexpectedly." }
        return String(describing: error)
    }
}

/// Listens on the Mac's `127.0.0.1:<port>` for the browser's OAuth redirect and relays each
/// connection, byte for byte, to `agy`'s listener on the same port inside the login container. The
/// bytes are carried, never parsed: `agy` alone reads the code and holds the PKCE secret it needs.
final class AntigravityCallbackRelay: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "xyz.blakeslee.nucleic.antigravity.relay")

    private init(listener: NWListener) { self.listener = listener }

    static func start(port: UInt16, manager: ContainerManager, container: String) -> AntigravityCallbackRelay? {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let params = NWParameters.tcp
        // Loopback only: this port must never be reachable off the Mac.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: endpointPort)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params) else { return nil }
        let relay = AntigravityCallbackRelay(listener: listener)
        let ready = DispatchSemaphore(value: 0)
        let started = LockedFlag()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: started.set(); ready.signal()
            case .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            Task { await relay.pump(connection, port: port, manager: manager, container: container) }
        }
        listener.start(queue: relay.queue)
        guard ready.wait(timeout: .now() + 2) == .success, started.value else {
            listener.cancel()
            return nil
        }
        return relay
    }

    func stop() { listener.cancel() }

    private func pump(_ connection: NWConnection, port: UInt16, manager: ContainerManager, container: String) async {
        connection.start(queue: queue)
        guard let bridge = try? await manager.exec(
            name: container, workdir: "/", env: ["PATH": "/usr/local/bin:/usr/bin:/bin"],
            argv: AntigravityCallbackBridge.argv(port: port), uid: Int(getuid()), gid: Int(getgid()))
        else {
            connection.cancel()
            return
        }
        // Browser to agy.
        let inbound = Task {
            while true {
                let chunk: Data? = await withCheckedContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                        data, _, isComplete, error in
                        if let data, !data.isEmpty {
                            continuation.resume(returning: data)
                        } else {
                            continuation.resume(returning: (isComplete || error != nil) ? nil : Data())
                        }
                    }
                }
                guard let chunk else { break }
                if !chunk.isEmpty { try? bridge.writeLine(Data(chunk.base64EncodedString().utf8)) }
            }
            bridge.closeStdin()
        }
        // agy to the browser.
        do {
            for try await line in bridge.stdoutLines {
                let text = String(decoding: line, as: UTF8.self)
                if text == AntigravityCallbackBridge.endOfStream { break }
                guard let bytes = Data(base64Encoded: text) else { continue }
                await withCheckedContinuation { continuation in
                    connection.send(content: bytes, completion: .contentProcessed { _ in continuation.resume() })
                }
            }
        } catch {}
        inbound.cancel()
        connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        bridge.closeStdin()
        _ = await bridge.wait()
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
#endif

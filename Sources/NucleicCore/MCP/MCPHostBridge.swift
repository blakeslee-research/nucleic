import Foundation

public typealias MCPClientTransportFactory = @Sendable (
    _ server: MCPServerConfig,
    _ scope: MCPBridgeScope,
    _ resolvedEnvironmentOrHeaders: [String: String]
) throws -> any MCPClientTransport

public actor MCPHostBridge: MCPBridgeProviding {
    public static let shared = MCPHostBridge()

    private struct InstanceKey: Hashable, Sendable {
        var serverID: String
        var projectID: UUID?

        var statusID: String { "\(serverID)#\(projectID?.uuidString ?? "global")" }
    }

    private final class Instance {
        var config: MCPServerConfig
        var launchScope: MCPBridgeScope
        var attachments: Set<UUID> = []
        var session: MCPClientSession?
        var startTask: Task<MCPClientSession, Error>?
        var startGeneration = UUID()
        var idleTask: Task<Void, Never>?
        var idleGeneration = UUID()
        var state: MCPServerStatus.State = .idle
        var startedAt: Date?
        var lastError: String?
        var restartDates: [Date] = []
        var restartsExhausted = false

        init(config: MCPServerConfig, scope: MCPBridgeScope) {
            self.config = config
            launchScope = scope
        }
    }

    private let secrets: any MCPSecretResolving
    private let idleTimeout: TimeInterval
    private let transportFactory: MCPClientTransportFactory
    private let now: @Sendable () -> Date
    private let sleeper: @Sendable (UInt64) async -> Void
    private var instances: [InstanceKey: Instance] = [:]
    /// Sessions that have been detached and not registered again. A bridged request can be in flight
    /// across the actor hop that detaches its run, and `attach` used to answer it by re-inserting the
    /// session into `attachments` — which pins the instance open forever, because the detach that
    /// would have released it has already happened and nothing will run a second one. Membership here
    /// makes that attach fail instead. Entries are removed by `reactivate(scope:)`, and the oldest
    /// are dropped once there are more than `retiredSessionLimit` of them — the guard only has to
    /// outlive requests that were in flight at teardown, which is seconds, so a bounded window keeps
    /// a long-lived app from accumulating one entry per session it ever ran.
    private var retiredSessions: Set<UUID> = []
    private var retiredOrder: [UUID] = []
    private let retiredSessionLimit = 256

    public init(
        secrets: any MCPSecretResolving = MCPSecretStore(),
        idleTimeout: TimeInterval = 600,
        transportFactory: MCPClientTransportFactory? = nil
    ) {
        self.init(
            secrets: secrets,
            idleTimeout: idleTimeout,
            transportFactory: transportFactory,
            now: { Date() },
            sleeper: { try? await Task.sleep(nanoseconds: $0) })
    }

    /// Restart backoff and the 300-second restart window are driven by injected time so tests can
    /// exercise the cap without actually waiting for it.
    init(
        secrets: any MCPSecretResolving = MCPSecretStore(),
        idleTimeout: TimeInterval = 600,
        transportFactory: MCPClientTransportFactory? = nil,
        now: @escaping @Sendable () -> Date,
        sleeper: @escaping @Sendable (UInt64) async -> Void
    ) {
        self.secrets = secrets
        self.idleTimeout = max(0, idleTimeout)
        self.transportFactory = transportFactory ?? Self.defaultTransport
        self.now = now
        self.sleeper = sleeper
    }

    public func initialize(server: MCPServerConfig, scope: MCPBridgeScope) async throws -> MCPServerInfo {
        let (key, instance) = try attach(server: server, scope: scope)
        let session = try await session(for: key, instance: instance)
        do { return try await session.initialize() }
        catch { await recordCallFailure(error, instance: instance, session: session); throw error }
    }

    public func listTools(
        server: MCPServerConfig, scope: MCPBridgeScope
    ) async throws -> [MCPToolDefinition] {
        let (key, instance) = try attach(server: server, scope: scope)
        let session = try await session(for: key, instance: instance)
        do {
            return try await session.listTools()
        } catch {
            await recordCallFailure(error, instance: instance, session: session)
            throw error
        }
    }

    public func callTool(
        server: MCPServerConfig,
        scope: MCPBridgeScope,
        name: String,
        arguments: JSONValue?
    ) async throws -> JSONValue {
        let (key, instance) = try attach(server: server, scope: scope)
        let session = try await session(for: key, instance: instance)
        do { return try await session.callTool(name: name, arguments: arguments) }
        catch { await recordCallFailure(error, instance: instance, session: session); throw error }
    }

    public func forward(
        server: MCPServerConfig,
        scope: MCPBridgeScope,
        method: String,
        params: JSONValue?
    ) async throws -> JSONValue {
        let (key, instance) = try attach(server: server, scope: scope)
        let session = try await session(for: key, instance: instance)
        do { return try await session.forward(method: method, params: params) }
        catch { await recordCallFailure(error, instance: instance, session: session); throw error }
    }

    public func detach(scope: MCPBridgeScope) async {
        // Retire before releasing, so a request that is already suspended inside the actor cannot
        // slip an attach in between the two.
        retire(scope.sessionID)
        for (key, instance) in instances where instance.attachments.remove(scope.sessionID) != nil {
            guard instance.attachments.isEmpty else { continue }
            scheduleIdleStop(key: key, instance: instance)
        }
    }

    /// Accept `scope`'s session again. Only a fresh registration calls this — `MCPApprovalServer`
    /// does it as part of `registerBridgedServers`, which is the one place that knows a live run owns
    /// the session id and will detach it again when it ends. An incoming `initialize` deliberately
    /// does *not* reactivate: the harness's own MCP client is the party racing the teardown, so
    /// letting its request clear the retirement would restore exactly the leak this guards.
    public func reactivate(scope: MCPBridgeScope) async {
        guard retiredSessions.remove(scope.sessionID) != nil else { return }
        retiredOrder.removeAll { $0 == scope.sessionID }
    }

    private func retire(_ sessionID: UUID) {
        guard retiredSessions.insert(sessionID).inserted else { return }
        retiredOrder.append(sessionID)
        while retiredOrder.count > retiredSessionLimit {
            retiredSessions.remove(retiredOrder.removeFirst())
        }
    }

    public func stop(serverID: String) async {
        let targets = instances.filter { $0.key.serverID == serverID }
        for (_, instance) in targets {
            await stop(instance: instance, state: .stopped)
            // An explicit stop/restart is a deliberate user action, so it re-arms the budget the
            // automatic restarts spent.
            instance.restartDates.removeAll()
            instance.restartsExhausted = false
            instance.lastError = nil
        }
    }

    public func restart(serverID: String) async {
        let targets = instances.filter { $0.key.serverID == serverID }
        for (key, instance) in targets {
            await stop(instance: instance, state: .stopped)
            instance.restartDates.removeAll()
            instance.restartsExhausted = false
            instance.lastError = nil
            do { _ = try await session(for: key, instance: instance) }
            catch { markFailed(instance, error: error) }
        }
    }

    public func shutdownAll() async {
        for instance in Array(instances.values) { await stop(instance: instance, state: .stopped) }
    }

    public func probe(config: MCPServerConfig) async throws -> (MCPServerInfo, [MCPToolDefinition]) {
        let scope = MCPBridgeScope(
            projectID: config.projectID,
            sessionID: UUID(),
            worktree: config.cwd)
        let resolved = try resolveSecrets(for: config)
        let transport = try transportFactory(config, scope, resolved)
        let session = MCPClientSession(transport: transport, scope: scope, serverName: config.name)
        do {
            let info = try await session.initialize()
            let tools = try await session.listTools()
            await session.close()
            return (info, tools)
        } catch {
            await session.close()
            throw error
        }
    }

    public func statuses() async -> [MCPServerStatus] {
        var result: [MCPServerStatus] = []
        for (key, instance) in Array(instances) {
            if let session = instance.session, !(await session.isHealthy()),
                let failure = await session.failureDescription()
            {
                instance.state = .failed
                instance.lastError = failure
                instance.session = nil
                // Dropping the reference is not enough: close it so the child process and its
                // pipes (or the HTTP stream) actually go away.
                await session.close()
            }
            let pid: Int32? = if let session = instance.session { await session.pid } else { nil }
            let cachedCount: Int? = if let session = instance.session {
                await session.cachedToolCount
            } else { nil }
            result.append(MCPServerStatus(
                id: key.statusID,
                serverID: key.serverID,
                name: instance.config.name,
                placement: .host,
                state: instance.state,
                pid: pid,
                startedAt: instance.startedAt,
                lastError: instance.lastError,
                toolCount: cachedCount,
                attachedSessionIDs: instance.attachments.sorted {
                    $0.uuidString < $1.uuidString
                },
                containerName: nil,
                restartsExhausted: instance.restartsExhausted))
        }
        return result.sorted { $0.id < $1.id }
    }

    /// A stdio server is a real child process: it is started with a working directory, an
    /// environment and a set of roots derived from whichever project first asked for it, so two
    /// projects must never share one. Its key therefore always carries the attaching scope's
    /// project. An HTTP server is a remote endpoint we merely hold a connection to, with no
    /// per-project state on our side, so one instance may serve every project.
    private static func instanceKey(
        server: MCPServerConfig, scope: MCPBridgeScope
    ) -> InstanceKey {
        switch server.transport {
        case .stdio:
            return InstanceKey(
                serverID: server.id, projectID: scope.projectID ?? server.projectID)
        case .http:
            return InstanceKey(serverID: server.id, projectID: nil)
        }
    }

    private func attach(
        server: MCPServerConfig, scope: MCPBridgeScope
    ) throws -> (InstanceKey, Instance) {
        guard !retiredSessions.contains(scope.sessionID) else {
            throw MCPBridgeError.detached(scope.sessionID)
        }
        let key = Self.instanceKey(server: server, scope: scope)
        let instance: Instance
        if let current = instances[key] {
            instance = current
            if current.session == nil && current.startTask == nil { current.config = server }
        } else {
            instance = Instance(config: server, scope: scope)
            instances[key] = instance
        }
        instance.attachments.insert(scope.sessionID)
        // `launchScope` is deliberately *not* re-pointed at the newest attacher: the process keeps
        // the worktree it was launched for, and so does the `roots/list` answer it gives.
        instance.idleGeneration = UUID()
        instance.idleTask?.cancel()
        instance.idleTask = nil
        return (key, instance)
    }

    private func session(for key: InstanceKey, instance: Instance) async throws -> MCPClientSession {
        guard instance.config.placement == .host else {
            throw MCPClientError.protocolViolation("MCPHostBridge only accepts host-placed servers")
        }
        if let session = instance.session {
            if await session.isHealthy() { return session }
            let failure = await session.failureDescription()
            let diagnostic = (await session.diagnosticLines()).suffix(20).joined(separator: "\n")
            let detail = failure ?? diagnostic
            instance.session = nil
            instance.state = .failed
            instance.lastError = detail
            await session.close()
        }
        if let startTask = instance.startTask {
            let generation = instance.startGeneration
            let session = try await startTask.value
            guard instance.startGeneration == generation else {
                await session.close()
                throw CancellationError()
            }
            if instance.session == nil {
                instance.startTask = nil
                instance.session = session
                instance.state = .running
                instance.startedAt = Date()
                instance.lastError = nil
                instance.restartsExhausted = false
            }
            return session
        }

        let now = self.now()
        instance.restartDates.removeAll { now.timeIntervalSince($0) >= 300 }
        var delayNanoseconds: UInt64 = 0
        if instance.state == .failed {
            guard instance.restartDates.count < 3 else {
                instance.restartsExhausted = true
                throw MCPClientError.transportClosed(
                    instance.lastError ?? "MCP server exceeded its restart limit")
            }
            instance.restartDates.append(now)
            let delay = min(pow(2.0, Double(instance.restartDates.count - 1)), 4.0)
            delayNanoseconds = UInt64(delay * 1_000_000_000)
        }

        instance.state = .starting
        let generation = UUID()
        instance.startGeneration = generation
        let config = instance.config
        let scope = instance.launchScope
        let secrets = self.secrets
        let factory = transportFactory
        let sleeper = self.sleeper
        let task = Task<MCPClientSession, Error> {
            if delayNanoseconds > 0 { await sleeper(delayNanoseconds) }
            let values: [String: MCPEnvValue]
            switch config.transport {
            case .stdio(_, _, let env): values = env
            case .http(_, let headers): values = headers
            }
            let resolved = try secrets.resolve(values)
            let transport = try factory(config, scope, resolved)
            let session = MCPClientSession(
                transport: transport, scope: scope, serverName: config.name)
            do {
                _ = try await session.initialize()
                return session
            } catch {
                await session.close()
                throw error
            }
        }
        instance.startTask = task
        do {
            let session = try await task.value
            guard instance.startGeneration == generation else {
                await session.close()
                throw CancellationError()
            }
            instance.startTask = nil
            instance.session = session
            instance.state = .running
            instance.startedAt = Date()
            instance.lastError = nil
            // A start that succeeded is a start that succeeded, whether it followed an exhausted
            // budget that has since aged out of the window or an explicit restart. Leaving the flag
            // set would keep telling the user the server is unrecoverable while it is serving.
            instance.restartsExhausted = false
            return session
        } catch {
            if instance.startGeneration == generation, instance.startTask != nil {
                instance.startTask = nil
                markFailed(instance, error: error)
            }
            throw error
        }
    }

    private func recordCallFailure(
        _ error: Error,
        instance: Instance,
        session: MCPClientSession
    ) async {
        guard !(await session.isHealthy()) else { return }
        if instance.session === session { instance.session = nil }
        let failure = await session.failureDescription()
        let diagnostic = (await session.diagnosticLines()).suffix(20).joined(separator: "\n")
        let detail = failure ?? diagnostic
        instance.state = .failed
        instance.lastError = detail.isEmpty ? failureDetail(error) : detail
        await session.close()
    }

    private func scheduleIdleStop(key: InstanceKey, instance: Instance) {
        let generation = UUID()
        instance.idleGeneration = generation
        let nanoseconds = UInt64(min(idleTimeout, Double(UInt64.max) / 1_000_000_000) * 1_000_000_000)
        instance.idleTask = Task { [weak self, sleeper] in
            await sleeper(nanoseconds)
            // `sleeper` swallows cancellation the way the backoff path wants it to, so the check
            // is here: a server that was re-attached, stopped or restarted while this task waited
            // must not be torn down by it. `idleStop`'s generation guard backstops this.
            guard !Task.isCancelled else { return }
            await self?.idleStop(key: key, generation: generation)
        }
    }

    private func idleStop(key: InstanceKey, generation: UUID) async {
        guard let instance = instances[key], instance.idleGeneration == generation,
            instance.attachments.isEmpty
        else { return }
        await stop(instance: instance, state: .stopped)
    }

    private func stop(instance: Instance, state: MCPServerStatus.State) async {
        instance.idleGeneration = UUID()
        instance.idleTask?.cancel()
        instance.idleTask = nil
        instance.startGeneration = UUID()
        instance.startTask?.cancel()
        instance.startTask = nil
        let session = instance.session
        instance.session = nil
        await session?.close()
        instance.state = state
        instance.startedAt = nil
    }

    private func markFailed(_ instance: Instance, error: Error) {
        instance.state = isMissingRuntime(error) ? .missingRuntime : .failed
        instance.lastError = failureDetail(error)
        instance.startedAt = nil
    }

    private func resolveSecrets(for config: MCPServerConfig) throws -> [String: String] {
        switch config.transport {
        case .stdio(_, _, let env): return try secrets.resolve(env)
        case .http(_, let headers): return try secrets.resolve(headers)
        }
    }

    private func failureDetail(_ error: Error) -> String {
        (error as? MCPClientError)?.description ?? error.localizedDescription
    }

    private func isMissingRuntime(_ error: Error) -> Bool {
        let text = failureDetail(error).lowercased()
        return text.contains("not found on path") || text.contains("no such file")
    }

    private static func defaultTransport(
        server: MCPServerConfig,
        scope: MCPBridgeScope,
        resolved: [String: String]
    ) throws -> any MCPClientTransport {
        switch server.transport {
        case .stdio(let command, let args, _):
            return MCPStdioTransport(
                command: command,
                arguments: args,
                environment: resolved,
                cwd: server.cwd ?? scope.worktree ?? NSHomeDirectory())
        case .http(let url, _):
            return MCPHTTPTransport(url: url, headers: resolved)
        }
    }
}

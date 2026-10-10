import Foundation
import HydrangeaProtocol
import HydrangeaRuntime

/// The semantics every runtime host owes a backend, as reusable checks. Each check builds what it
/// needs through the caller's factory and returns its violations as messages (empty = conforms),
/// so the SDK's fake and an embedding app's real adapters run the very same contract from their
/// own test targets.
public enum RuntimePortContract {
    /// First responder wins, unknown ids are reported, `cancelOutstanding` denies every waiter,
    /// and `outstandingRequests` lists waiters oldest first.
    public static func checkApprovalBroker(
        _ makeBroker: @Sendable () -> any HydrangeaApprovalBroker
    ) async -> [String] {
        var failures: [String] = []
        let session = SessionID(rawValue: "contract")
        func request(_ id: String, at seconds: TimeInterval) -> ApprovalRequest {
            ApprovalRequest(
                id: ApprovalID(rawValue: id), sessionID: session, toolCallID: nil,
                toolName: "contract_tool", input: .object(["n": .string(id)]), title: id,
                risk: .execute, createdAt: Date(timeIntervalSince1970: seconds))
        }
        func settle(_ broker: any HydrangeaApprovalBroker, count: Int) async -> Bool {
            for _ in 0..<5_000 {
                if await broker.outstandingRequests().count == count { return true }
                await Task.yield()
            }
            return false
        }

        // First responder wins.
        do {
            let broker = makeBroker()
            let req = request("first", at: 1)
            let waiter = Task { await broker.waitForDecision(req) }
            if !(await settle(broker, count: 1)) { failures.append("waiter never registered") }
            let first = await broker.resolve(req.id, .allow(), by: "a")
            let second = await broker.resolve(req.id, .deny(reason: "late"), by: "b")
            let unknown = await broker.resolve(ApprovalID(rawValue: "missing"), .allow(), by: "a")
            if first != .resolved { failures.append("first resolve was \(first)") }
            if second != .alreadyResolved { failures.append("second resolve was \(second)") }
            if unknown != .unknownID { failures.append("unknown id resolve was \(unknown)") }
            let resolved = await waiter.value
            if resolved.decidedBy != "a" || resolved.decision != .allow() {
                failures.append("waiter got \(resolved.decision) by \(resolved.decidedBy)")
            }
            if !(await broker.outstandingRequests()).isEmpty {
                failures.append("resolved request still outstanding")
            }
        }

        // Ordering, then teardown denies every waiter.
        do {
            let broker = makeBroker()
            let later = Task { await broker.waitForDecision(request("later", at: 20)) }
            _ = await settle(broker, count: 1)
            let earlier = Task { await broker.waitForDecision(request("earlier", at: 10)) }
            _ = await settle(broker, count: 2)
            let order = await broker.outstandingRequests().map(\.id.rawValue)
            if order != ["earlier", "later"] { failures.append("outstanding order \(order)") }
            await broker.cancelOutstanding(reason: "teardown")
            for waiter in [later, earlier] {
                let resolved = await waiter.value
                if resolved.decision != .deny(reason: "teardown") {
                    failures.append("teardown resumed a waiter with \(resolved.decision)")
                }
            }
            if !(await broker.outstandingRequests()).isEmpty {
                failures.append("cancelled requests still outstanding")
            }
        }

        // A fresh broker remembers nothing.
        do {
            let broker = makeBroker()
            if await broker.cachedDecision(toolName: "contract_tool", input: .null) != nil {
                failures.append("fresh broker answered from memory")
            }
        }
        return failures
    }
}

// MARK: - Credentials, workspaces, tool endpoint, supervision, edit gate, composed host

/// What a credential contract run seeds a port with: the Claude bearer the host would hold, and the
/// Codex plan. A factory maps it onto its own store.
public struct CredentialContractSeed: Sendable {
    public var claudeToken: String?
    public var codexPlan: String?

    public init(claudeToken: String? = nil, codexPlan: String? = nil) {
        self.claudeToken = claudeToken
        self.codexPlan = codexPlan
    }
}

/// What an edit-gate contract run seeds a port with: files another agent holds (an edit to one must
/// not be cleared) and paths that belong to a different project (a scope check must flag them).
public struct EditGateContractScenario: Sendable {
    public var heldFiles: [String]
    public var outOfScope: [String]

    public init(heldFiles: [String] = [], outOfScope: [String] = []) {
        self.heldFiles = heldFiles
        self.outOfScope = outOfScope
    }
}

/// A process that never produces output and exits only when it is signalled (SIGTERM, SIGKILL or
/// SIGINT) or told to `finish`. Its pid is 0, so a host's tree-walking escalation cannot reach a real
/// process, and its output went silent an hour ago, so a stall detector sees a hang at once.
public final class ContractProcessHandle: ProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var exitCode: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var received: [Int32] = []
    private let silentSince = DispatchTime.now().uptimeNanoseconds &- 3_600_000_000_000

    public init() {}

    /// Every signal sent so far, in order.
    public var signals: [Int32] { lock.withLock { received } }

    public var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    public var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    public var processID: Int32 { 0 }
    public var lastActivityNanos: UInt64 { silentSince }
    public func writeLine(_ data: Data) throws {}
    public func closeStdin() {}

    public func sendSignal(_ sig: Int32) {
        lock.withLock { received.append(sig) }
        if sig == SIGTERM || sig == SIGKILL || sig == SIGINT { finish(128 + sig) }
    }

    public func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let code = exitCode {
                lock.unlock()
                continuation.resume(returning: code)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    /// End the process with `code`.
    public func finish(_ code: Int32 = 0) {
        let pending: [CheckedContinuation<Int32, Never>] = lock.withLock {
            guard exitCode == nil else { return [] }
            exitCode = code
            let pending = waiters
            waiters = []
            return pending
        }
        for continuation in pending { continuation.resume(returning: code) }
    }
}

private actor ContractStallLog {
    private(set) var reports: [ProcessStallReport] = []
    func add(_ report: ProcessStallReport) { reports.append(report) }
}

extension RuntimePortContract {
    private static var contractSession: SessionID { SessionID(rawValue: "contract-session") }

    /// A bearer is returned only for the kind the host holds, is stable across calls, and no
    /// environment a port builds ever carries a refresh token.
    public static func checkCredentials(
        _ make: @Sendable (CredentialContractSeed) -> any HydrangeaCredentialPort
    ) async -> [String] {
        var failures: [String] = []
        let seeded = make(CredentialContractSeed(claudeToken: "contract-token", codexPlan: "pro"))
        for attempt in 1...2 {
            if await seeded.freshAccessToken(.claudeOAuth) != "contract-token" {
                failures.append("claude bearer was not returned (call \(attempt))")
            }
        }
        if await seeded.subscriptionPlan(.codexAuth) != "pro" {
            failures.append("codex plan was not returned")
        }
        if await seeded.freshAccessToken(.githubToken) != nil {
            failures.append("a kind the host does not hold answered a bearer")
        }
        if await seeded.subscriptionPlan(.claudeOAuth) != nil {
            failures.append("a kind with no plan answered one")
        }
        for backend in [BackendID.claudeCode, .codex, .grok] {
            do {
                let env = try await seeded.agentEnvironment(for: backend, placement: .host)
                for key in env.keys where key.uppercased().contains("REFRESH") {
                    failures.append("\(backend) environment carries \(key)")
                }
            } catch {
                failures.append("agentEnvironment threw for \(backend) on the host: \(error)")
            }
        }

        let signedOut = make(CredentialContractSeed())
        if await signedOut.freshAccessToken(.claudeOAuth) != nil {
            failures.append("signed-out port answered a claude bearer")
        }
        if await signedOut.subscriptionPlan(.codexAuth) != nil {
            failures.append("signed-out port answered a codex plan")
        }
        return failures
    }

    /// Host placement: prepare binds the endpoint's hook env, launch runs the process (and, for a
    /// port that runs real processes, the workspace env reaches it with the spec's own env winning),
    /// and the run-lifecycle calls are inert for a host run.
    public static func checkWorkspaceExec(
        _ make: @Sendable () -> any HydrangeaWorkspaceExecPort, runsRealProcesses: Bool
    ) async -> [String] {
        var failures: [String] = []
        let port = make()
        let lease = ToolEndpointLease(
            token: "contract-lease", url: "http://127.0.0.1:1/mcp", mcpConfigJSON: "{}", tools: [],
            hookEnv: ["CONTRACT_HOOK": "1"])
        do {
            let bare = try await port.prepare(.host, session: contractSession, endpoint: nil)
            if bare.placement != .host { failures.append("host workspace has placement \(bare.placement)") }
            if bare.containerName != nil { failures.append("host workspace names a container") }
            if bare.hostShellSocketPath != nil { failures.append("host workspace has a shell socket") }
            if !bare.instrumentationEnv.isEmpty {
                failures.append("host workspace without an endpoint is instrumented")
            }
            if bare.workdir.isEmpty { failures.append("host workspace has no workdir") }

            let workspace = try await port.prepare(.host, session: contractSession, endpoint: lease)
            if workspace.instrumentationEnv["CONTRACT_HOOK"] != "1" {
                failures.append("endpoint hook env did not reach the workspace")
            }

            let echo = try await port.launch(
                ProcessSpec(
                    executable: "/bin/echo", args: ["contract-output"], cwd: workspace.workdir),
                in: workspace, as: nil)
            var lines: [String] = []
            do {
                for try await line in echo.stdoutLines {
                    lines.append(String(decoding: line, as: UTF8.self))
                }
            } catch { failures.append("stdout stream failed: \(error)") }
            let code = await echo.wait()
            if code != 0 { failures.append("echo exited \(code)") }
            if runsRealProcesses, lines != ["contract-output"] {
                failures.append("echo printed \(lines)")
            }

            if runsRealProcesses {
                func printHook(overriding value: String?) async throws -> String {
                    let spec = ProcessSpec(
                        executable: "/bin/sh", args: ["-c", "printf %s \"$CONTRACT_HOOK\""],
                        cwd: workspace.workdir,
                        env: value.map { ["CONTRACT_HOOK": $0] } ?? [:])
                    let handle = try await port.launch(spec, in: workspace, as: nil)
                    var out = ""
                    for try await line in handle.stdoutLines {
                        out += String(decoding: line, as: UTF8.self)
                    }
                    _ = await handle.wait()
                    return out
                }
                let inherited = try await printHook(overriding: nil)
                if inherited != "1" { failures.append("workspace env reached the process as \(inherited)") }
                let overridden = try await printHook(overriding: "2")
                if overridden != "2" { failures.append("spec env lost to workspace env: \(overridden)") }
            }

            if await port.attachRun(workspace, onLost: {}) != nil {
                failures.append("a host run was attached to a workspace")
            }
            await port.release(workspace, attachment: nil)
            if await port.diagnoseAbnormalExit(workspace) != nil {
                failures.append("a host run has an abnormal-exit diagnosis")
            }
        } catch {
            failures.append("host workspace threw: \(error)")
        }
        return failures
    }

    /// Leases are distinct, release is idempotent, and skipping through a released (or unrelated)
    /// lease is a harmless no-op.
    public static func checkToolEndpoint(
        _ make: @Sendable () -> any HydrangeaToolEndpointPort
    ) async -> [String] {
        var failures: [String] = []
        let port = make()
        let request = ToolEndpointRequest(
            sessionID: contractSession, backend: .claudeCode, placement: .host,
            grants: PlatformToolGrants(), extensions: RunExtensions())
        let callbacks = ToolEndpointCallbacks(
            permissionPrompt: { call in .allow(updatedInput: call.input) },
            preToolUse: { _ in .allow })
        do {
            let first = try await port.lease(request, callbacks: callbacks)
            let second = try await port.lease(request, callbacks: callbacks)
            if first.token.isEmpty || second.token.isEmpty { failures.append("lease has an empty token") }
            if first.token == second.token { failures.append("two leases share a token") }
            if first.url.isEmpty { failures.append("lease has no url") }

            let skippable = ToolCall(
                toolCallID: "contract-call", name: "contract_tool",
                input: .object(["command": .string("sleep 60")]))
            await port.skipToolCall(first, call: skippable)
            await port.release(first)
            await port.release(first)
            await port.skipToolCall(first, call: skippable)
            await port.release(second)
        } catch {
            failures.append("lease threw: \(error)")
        }
        return failures
    }

    /// A hung process is reported once with the supervisor's label, a watch that has ended reports
    /// nothing more, and `end` is idempotent. When `deliversSignals`, terminate and interrupt reach
    /// the process. `stallDriver` plays the detector for a port with no detector of its own.
    public static func checkProcessSupervision(
        _ make: @Sendable () -> any HydrangeaProcessSupervisionPort,
        deliversSignals: Bool,
        stallDriver: (@Sendable (SupervisionToken) async -> Void)? = nil
    ) async -> [String] {
        var failures: [String] = []
        let port = make()
        let tick: UInt64 = 10_000_000
        let quick = ProcessStallConfig(
            sampleIntervalNanos: tick, idleThresholdNanos: 2 * tick, lowCPUSustainNanos: tick)
        let never = ProcessStallConfig(
            sampleIntervalNanos: tick, idleThresholdNanos: 86_400_000_000_000,
            lowCPUSustainNanos: tick)

        // A hang is reported once.
        do {
            let handle = ContractProcessHandle()
            let log = ContractStallLog()
            let token = await port.supervise(
                handle, session: contractSession, label: "contract-stall", config: quick,
                onStall: { await log.add($0) })
            if let stallDriver {
                await stallDriver(token)
            } else {
                var polls = 0
                while polls < 500, await log.reports.isEmpty {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    polls += 1
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            let reports = await log.reports
            if reports.count != 1 {
                failures.append("a hang was reported \(reports.count) times")
            }
            if let report = reports.first {
                if report.label != "contract-stall" { failures.append("report label \(report.label)") }
                if report.stallID.isEmpty { failures.append("report has no stall id") }
                if report.idleNanos == 0 { failures.append("report has no idle time") }
            }
            await port.end(token)
            await port.end(token)
            handle.finish()
        }

        // Nothing reports after `end`.
        do {
            let handle = ContractProcessHandle()
            let log = ContractStallLog()
            let token = await port.supervise(
                handle, session: contractSession, label: "contract-ended", config: never,
                onStall: { await log.add($0) })
            await port.end(token)
            if let stallDriver { await stallDriver(token) }
            try? await Task.sleep(nanoseconds: 60_000_000)
            if !(await log.reports.isEmpty) { failures.append("a watch reported after end") }
            handle.finish()
        }

        if deliversSignals {
            for tree in [false, true] {
                let handle = ContractProcessHandle()
                await port.terminate(handle, tree: tree, graceNanos: 100_000_000)
                if !handle.signals.contains(SIGTERM) {
                    failures.append("terminate(tree: \(tree)) sent \(handle.signals)")
                }
            }
            let handle = ContractProcessHandle()
            await port.interruptThenKill(handle, graceNanos: 100_000_000)
            if !handle.signals.contains(SIGINT) {
                failures.append("interruptThenKill sent \(handle.signals)")
            }
        } else {
            await port.terminate(ContractProcessHandle(), tree: true, graceNanos: 1_000_000)
            await port.interruptThenKill(ContractProcessHandle(), graceNanos: 1_000_000)
        }
        return failures
    }

    /// An edit to a held file is not cleared (waiting and denial both count), a free one is; a path
    /// in another project is flagged and an ordinary one is not; and observations are accepted.
    public static func checkEditGate(
        _ make: @Sendable (EditGateContractScenario) async -> any HydrangeaEditGatePort
    ) async -> [String] {
        var failures: [String] = []
        let held = "/contract/repo/held.swift"
        let free = "/contract/repo/free.swift"
        let foreign = "/contract/other-project/file.swift"
        let port = await make(EditGateContractScenario(heldFiles: [held], outOfScope: [foreign]))

        if await port.clearEdit(
            session: contractSession, task: "edit", files: [free], toolCallID: "c1") != .clear
        {
            failures.append("a free file was not cleared")
        }
        if await port.clearEdit(
            session: contractSession, task: "edit", files: [free, held], toolCallID: "c2") == .clear
        {
            failures.append("a held file was cleared")
        }
        if await port.clearShellWrites(
            session: contractSession, command: "echo hello", workdir: "/contract/repo",
            toolCallID: "c3") != .clear
        {
            failures.append("a command that writes nothing was not cleared")
        }
        if await port.checkScope(session: contractSession, paths: [free]) != nil {
            failures.append("an ordinary path was flagged out of scope")
        }
        if let mismatch = await port.checkScope(session: contractSession, paths: [foreign]) {
            if mismatch.message.isEmpty { failures.append("scope mismatch has no message") }
            if mismatch.paths.isEmpty { failures.append("scope mismatch names no path") }
        } else {
            failures.append("a path in another project was not flagged")
        }

        for observation: WorkspaceObservation in [
            .gitOp(argv: ["status"], exitCode: 0), .ghOp(argv: ["pr", "list"], exitCode: 0),
            .command(argv: ["ls"], cwd: "/contract/repo", exitCode: 0), .shell([]),
        ] {
            await port.observe(observation, session: contractSession)
        }

        let open = await make(EditGateContractScenario())
        if await open.clearEdit(
            session: contractSession, task: "edit", files: [held], toolCallID: nil) != .clear
        {
            failures.append("a port with nothing held refused an edit")
        }
        return failures
    }

    /// What a composed host owes beyond its parts: brokers are scoped per session and a session's
    /// second lookup reaches the first one's waiters, and a concern's state survives re-reading the
    /// host's property (a lease taken through one read is released through another; a supervision
    /// started through one is ended through another).
    public static func checkRuntimeHost(_ host: any HydrangeaRuntimeHost) async -> [String] {
        var failures: [String] = []
        let one = SessionID(rawValue: "contract-host-one")
        let two = SessionID(rawValue: "contract-host-two")

        let request = ApprovalRequest(
            id: ApprovalID(rawValue: "contract-host-request"), sessionID: one, toolCallID: nil,
            toolName: "contract_tool", input: .null, title: "contract", risk: .execute,
            createdAt: Date(timeIntervalSince1970: 1))
        let waiter = Task { await host.approvals(for: one).waitForDecision(request) }
        var parked = false
        for _ in 0..<5_000 {
            if await host.approvals(for: one).outstandingRequests().count == 1 {
                parked = true
                break
            }
            await Task.yield()
        }
        if !parked { failures.append("a session's second broker lookup missed its waiter") }
        if !(await host.approvals(for: two).outstandingRequests().isEmpty) {
            failures.append("another session's broker saw the waiter")
        }
        let outcome = await host.approvals(for: one).resolve(request.id, .allow(), by: "contract")
        if outcome != .resolved { failures.append("resolving through a second lookup was \(outcome)") }
        _ = await waiter.value

        do {
            let lease = try await host.toolEndpoint.lease(
                ToolEndpointRequest(
                    sessionID: one, backend: .claudeCode, placement: .host,
                    grants: PlatformToolGrants(), extensions: RunExtensions()),
                callbacks: ToolEndpointCallbacks(preToolUse: { _ in .allow }))
            let workspace = try await host.workspaces.prepare(
                .host, session: one, endpoint: lease)
            if lease.hookEnv.contains(where: { workspace.instrumentationEnv[$0.key] != $0.value }) {
                failures.append("a workspace prepared against a lease lost its hook env")
            }
            await host.toolEndpoint.release(lease)
        } catch {
            failures.append("lease and prepare through the host threw: \(error)")
        }

        let handle = ContractProcessHandle()
        let token = await host.supervision.supervise(
            handle, session: one, label: "contract-host", config: ProcessStallConfig(),
            onStall: { _ in })
        await host.supervision.end(token)
        handle.finish()

        if host.approvalPolicy.shouldAutoApprove(
            autoApprove: false, toolName: "contract_tool", input: .null)
        {
            failures.append("policy auto-approved with auto mode off")
        }
        return failures
    }
}

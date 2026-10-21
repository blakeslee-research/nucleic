import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaPluginKit
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces

@testable import HydrangeaNode

struct P11Policy: HydrangeaApprovalPolicy {
    func risk(toolName: String, input: JSONValue) -> Risk { .execute }
    func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { true }
}
struct P11Resolver: WorkspaceLeaseSpecResolver {
    func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws -> WorkspaceLeaseResolution {
        .init(spec: .container(Self.container()), architecture: "arm64")
    }
    static func container(_ workdir: String = "/work") -> ContainerSpec {
        .init(name: "p11", image: "fake", mounts: [], workdir: workdir, env: [:], idleTimeout: 60,
              agentHomeStaging: "/staging", agentHomeWritable: "/home")
    }
}
actor P11Provider: WorkspaceExecProvider {
    let writes: Bool
    init(writes: Bool = false) { self.writes = writes }
    var processes: [FakeLeaseProcess] = []
    var released: [WorkspaceLease] = []
    var specs: [WorkspaceSpec] = []
    func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?, kind: WorkspaceLease.Kind)
        async throws -> WorkspaceLease {
        specs.append(spec)
        return .init(workspace: .init(name: "p11", workspaceClass: .sessionContainer), physicalName: "guest",
                     generation: 7, owner: owner, ownerGeneration: ownerGeneration, kind: kind, acquiredAt: Date())
    }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        if writes, case .container(let spec) = specs.last,
           let mount = spec.mounts.first(where: { $0.container == exec.workdir }) {
            try "from fake CLI\n".write(toFile: mount.host + "/run.txt", atomically: true, encoding: .utf8)
        }
        let child = FakeLeaseProcess(exec: exec, hold: lease, byteStreams: true)
        processes.append(child)
        return child
    }
    func release(_ lease: WorkspaceLease) async { released.append(lease) }
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async -> WorkspaceRunAttachment? {
        .init(id: "p11", leaseID: lease.id)
    }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
}
struct P11ForbiddenLauncher: AgentHostRunLauncher {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle { throw LeaseTestFailure("escaped to host") }
}
struct P11Factory: WorkspaceRunBackendFactory {
    let useTools: Bool
    func makeBackend(_ backend: BackendID, lease: WorkspaceLease, specification: WorkspaceSpec,
                     workspaces: any HydrangeaWorkspaceExecPort, peer: RunLeasePeer) async throws -> any AgentBackend {
        let endpoint = RunLeaseToolEndpoint(peer: peer)
        let base = AgentBackendHost(runtime: nil, hostRuns: P11ForbiddenLauncher(), approvals: InMemoryApprovalBroker(),
            toolEndpoint: { endpoint }, workspaces: { _ in workspaces }, approvalPolicy: P11Policy())
        return P11Backend(host: base.leasingRun(session: lease.owner, backend: backend, workspaces: workspaces,
                                              endpoint: endpoint, peer: peer), useTools: useTools)
    }
}
final class P11Backend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode
    let host: AgentBackendHost
    let useTools: Bool
    private let lock = NSLock()
    private var process: (any ProcessHandle)?
    init(host: AgentBackendHost, useTools: Bool) { self.host = host; self.useTools = useTools }
    var capabilities: BackendCapabilities { .init(interactiveApprovals: true, allowAlwaysScopes: [],
        canModifyToolInput: true, partialMessageStreaming: true, emitsThinking: false,
        emitsFileChangeEvents: false, nativeResume: true, sandboxModes: [], followUpWhileRunning: false) }
    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { output in
            let task = Task {
                var endpointLease: ToolEndpointLease?
                do {
                    let child = try await host.hostRuns.launch(.init(executable: "fake-agent", args: [], cwd: run.worktree))
                    lock.withLock { process = child }
                    var seq: UInt64 = 0
                    func emit(_ text: String) {
                        seq += 1
                        output.yield(AgentEvent(sessionID: run.sessionID, seq: seq, at: Date(), backend: Self.id,
                            nativeType: "fake", kind: .assistantText(.init(messageID: "m", text: text, isPartial: true))))
                    }
                    if useTools {
                        let endpoint = host.toolEndpoint()
                        let lease = try await endpoint.leaseRun(run, backend: Self.id, placement: .host, host: host,
                            callbacks: ToolEndpointCallbacks(permissionPrompt: ToolServerApprovals.permissionPrompt(
                                session: run.sessionID, broker: host.approvals, policy: P11Policy())))
                        endpointLease = lease
                        let result = try await Self.call(lease, name: "owner_echo", args: .object(["text": .string("owner-only")]))
                        emit(result)
                        let approval = try await Self.call(lease, name: "approve", args: .object([
                            "tool_name": .string("Bash"), "input": .object(["command": .string("make")])]))
                        emit(approval)
                    }
                    for try await line in child.stdoutLines {
                        let text = String(decoding: line, as: UTF8.self)
                        if text == "@throw" { throw LeaseTestFailure("backend failed") }
                        if text == "@finished" {
                            seq += 1
                            output.yield(AgentEvent(sessionID: run.sessionID, seq: seq, at: Date(), backend: Self.id,
                                nativeType: "fake", kind: .runFinished(.init(outcome: .completed))))
                        } else { emit(text) }
                    }
                    _ = await child.wait()
                    if let endpointLease { await host.toolEndpoint().release(endpointLease) }
                    output.finish()
                } catch { output.finish(throwing: error) }
            }
            output.onTermination = { _ in task.cancel() }
        }
    }
    static func call(_ lease: ToolEndpointLease, name: String, args: JSONValue) async throws -> String {
        var request = URLRequest(url: URL(string: lease.url)!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(lease.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try ProtocolJSON.encode(JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/call"),
            "params": .object(["name": .string(name), "arguments": args])]))
        let (data, _) = try await URLSession.shared.data(for: request)
        return String(decoding: data, as: UTF8.self)
    }
    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        start(.init(sessionID: resume.sessionID, worktree: resume.worktree,
                    prompt: resume.prompt ?? .init(parts: []), extensions: .init()))
    }
    func send(_ input: AgentInput) async throws {}
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func interrupt() async { lock.withLock { process }?.sendSignal(15) }
    func shutdown() async { await interrupt() }
}
actor P11Events {
    var events: [AgentEvent] = []
    var ended = false
    var failure: String?
    func consume(_ stream: AsyncThrowingStream<AgentEvent, Error>) async {
        do { for try await event in stream { events.append(event) } }
        catch { failure = String(describing: error) }
        ended = true
    }
    var texts: [String] { events.compactMap { if case .assistantText(let t) = $0.kind { return t.text }; return nil } }
}

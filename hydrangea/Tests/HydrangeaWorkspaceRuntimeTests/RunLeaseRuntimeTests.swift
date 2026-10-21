import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces
import Testing

@Suite("P11 runtime ports", .timeLimit(.minutes(1)))
struct RunLeaseRuntimeTests {
    @Test func cancellationAndChannelLossReleaseRPCWaiters() async throws {
        let peer = RunLeasePeer(send: { _ in })
        let call = Task { try await peer.call("approval") }
        try await Task.sleep(for: .milliseconds(20))
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        let another = Task { try await peer.call("endpoint.http") }
        await peer.close()
        await #expect(throws: LeaseStreamError.self) { try await another.value }
    }
    @Test func runPayloadPreservesFixedPolicyAndResume() throws {
        let run = RunSpec(sessionID: .init(rawValue: "owner"), worktree: "/work",
            prompt: .init(parts: [.text("go")]), model: "model", effort: "high", autoApprove: false,
            approvalPolicy: .fixed(rules: [.init(toolName: "Bash", pattern: "make", effect: .deny)]),
            extraEnv: ["TEST": "yes"], extraArgs: ["--one"], extensions: .init())
        let request = try RunLeaseSpecification(run, backendSessionID: "native", fork: true).request(backend: .claudeCode)
        let decoded = try RunLeaseCoding.decode(RunLeaseSpecification.self, request.specification)
        #expect(decoded.backendSessionID == "native" && decoded.fork)
        let started = decoded.start(session: run.sessionID, workdir: "/guest")
        #expect(started.worktree == "/guest")
        #expect(started.extraEnv == ["TEST": "yes"] && started.extraArgs == ["--one"])
        guard case .fixed(let rules) = started.approvalPolicy else { Issue.record("lost policy"); return }
        #expect(rules.count == 1 && rules[0].toolName == "Bash" && rules[0].pattern == "make")
        guard case .deny = rules[0].effect else { Issue.record("lost deny"); return }
    }
}

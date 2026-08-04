import Foundation
import Testing

@testable import NucleicCore

/// Keeps the generic ACP transport covered independently now that Grok has its own backend.
@Suite struct FakeACPContractTests {
    private func makeSandbox(fixture body: String) throws -> (
        worktree: URL, fixture: URL, root: URL
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-fakeacp-\(UUID().uuidString)")
        let worktree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let fixture = root.appendingPathComponent("fixture.json")
        try body.write(to: fixture, atomically: true, encoding: .utf8)
        return (worktree, fixture, root)
    }

    private func backend(executable: String) -> ACPBackend {
        let profile = ACPAgent(
            backend: .acp, displayName: "Fixture ACP", executable: "fixture-acp",
            launchArgs: [], sku: "acp-agent", containerHomeDirs: [], authEnvVars: [],
            credentialFile: nil, authenticationIsManagedByAgent: true)
        return ACPBackend(configuration: .init(agent: profile, executable: executable))
    }

    @Test(.timeLimit(.minutes(1))) func approvalAndStreamingRemainAvailableToACPAgents() async throws {
        let executable = productsDirectory.appendingPathComponent("fake-grok").path
        let sandbox = try makeSandbox(fixture: """
            {
              "sessionId": "generic-acp-session",
              "stopReason": "end_turn",
              "turn": [
                {"notify": {"sessionUpdate":"tool_call","toolCallId":"call_1","kind":"execute","status":"pending","rawInput":{"command":"rm -rf build/"}}},
                {"permission": {"toolCall": {"toolCallId":"call_1"}, "expect":"allow"}},
                {"notify": {"sessionUpdate":"tool_call_update","toolCallId":"call_1","status":"completed","content":[]}},
                {"notify": {"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"Hello from ACP"}}}
              ]
            }
            """)
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let backend = backend(executable: executable)
        let run = RunSpec(
            sessionID: SessionID(rawValue: "generic-acp-contract"),
            worktree: sandbox.worktree.path, prompt: AgentInput(text: "Say hello"),
            extraEnv: ["FAKE_GROK_FIXTURE": sandbox.fixture.path])

        var events: [AgentEvent] = []
        for try await event in backend.start(run) {
            events.append(event)
            if case .approvalRequested(let request) = event.kind {
                #expect(request.toolName == "Bash")
                try await backend.respond(to: request.id, .allow(), by: "test")
            }
        }
        #expect(events.allSatisfy { $0.backend == .acp })
        #expect(events.contains { $0.kind.tag == "approvalResolved" })
        #expect(events.contains {
            if case .assistantText(let chunk) = $0.kind { return chunk.text == "Hello from ACP" }
            return false
        })
        #expect(events.last?.kind.tag == "runFinished")
    }

    @Test func resumeAndPromptPreserveGenericACPCapabilities() {
        let resume = ResumeSpec(
            sessionID: SessionID(rawValue: "acp-resume-tools"),
            backendSessionID: "session-1", worktree: "/repo", allowHostExec: true,
            allowMacVMExec: true, allowMacVMComputer: true, allowLinuxVMExec: true,
            allowLinuxVMComputer: true, allowAgentContainers: true)
        let run = ACPBackend.runSpec(resuming: resume)
        #expect(run.allowHostExec && run.allowMacVMExec && run.allowMacVMComputer)
        #expect(run.allowLinuxVMExec && run.allowLinuxVMComputer && run.allowAgentContainers)

        let content = ACPBackend.promptContent(
            for: AgentInput(text: "Do the work"), systemPrompt: "mac_vm_exec is available")
        let blocks = content.arrayValue ?? []
        #expect(blocks.first?["text"]?.stringValue?.contains("mac_vm_exec is available") == true)
        #expect(blocks.last?["text"]?.stringValue == "Do the work")
    }
}

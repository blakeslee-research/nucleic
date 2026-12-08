import Foundation
import Testing

@testable import NucleicCore

@Suite("Orchestra orchestration mode")
struct OrchestrationModeTests {
    @Test func detectsOrchestraSentinel() {
        #expect(OrchestrationMode.isOrchestra("orchestra"))
        #expect(OrchestrationMode.isOrchestra("  Orchestra  "))  // trimmed, case-insensitive
        #expect(!OrchestrationMode.isOrchestra("xhigh"))
        #expect(!OrchestrationMode.isOrchestra("high"))
        #expect(!OrchestrationMode.isOrchestra(nil))
    }

    // MARK: - Supervisor effort qualifier

    // MARK: - Intelligent worker sentinel

    @Test func consentFramesSupervisorRoleAndDriveLoop() {
        // The contract that makes orchestra work: standing consent to fan out through Nucleic, and
        // the supervisor role framing + drive-loop tools.
        let consent = OrchestrationMode.consentPrompt.lowercased()
        #expect(consent.contains("standing consent"))
        #expect(consent.contains("supervisor"))
        #expect(consent.contains("nucleic_worker"))
        #expect(consent.contains("nucleic_supervise"))
        #expect(consent.contains("nucleic_reply_to_worker"))
        // The supervisor escalates genuinely user-facing decisions to the human directly — through
        // Nucleic's own question tool, which exists on every provider (Claude's built-in
        // AskUserQuestion does not, so naming that one would strand a Codex/Grok supervisor).
        #expect(consent.contains("nucleic_ask_user"))
        // Orchestra routes fan-out through Nucleic's managed workers, not the provider's native
        // Task/Agent spawn — the consent must steer the model off those blocked tools.
        #expect(consent.contains("do not use native task/agent"))
    }

    /// The provider's own fan-out must be absent, not merely denied after it has already produced a
    /// stock Task/Agent card. This is keyed to Orchestra itself so a missing handler fails closed.
    @Test func orchestraHardDisablesEveryNativeSubagentSurface() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "orchestra-native-tools"), worktree: "/repo",
            prompt: AgentInput(parts: []), orchestraActive: true)

        let roles = NucleicToolEndpoint.nativeRolesToBlock(for: run, backend: .claudeCode)
        #expect(roles.contains(.subagentSpawn))
        #expect(NativeSubagentPolicy.claudeLaunchArguments(blocking: roles)
            == ["--disallowedTools", "Task,Agent"])
        #expect(NativeSubagentPolicy.codexLaunchArguments(blocking: roles)
            == ["--disable", "multi_agent", "--disable", "multi_agent_v2"])
        #expect(NativeSubagentPolicy.grokLaunchArguments(blocking: roles) == ["--no-subagents"])
    }

    // MARK: - Unattended hang policy

    // MARK: - Plan parsing (the orchestrator's structured output)

    /// The plan tool's input schema is the structured-output contract, so parsing must be forgiving
    /// about presentation and strict only about what a worker actually needs: an unnamed batch is
    /// numbered rather than dropped, a task with no label gets a generic one, and a task with no
    /// prompt is dropped (a worker can't be given nothing to do).
    @Test func planParsingIsTolerantButDropsPromptlessTasks() {
        let call = MCPApprovalServer.parsePlanCall(
            .object([
                "plan": .string("first look, then build"),
                "batches": .array([
                    .object([
                        "purpose": .string("research"),
                        "tasks": .array([
                            .object(["task": .string("read A"), "prompt": .string("read file A")]),
                            .object(["prompt": .string("read file B")]),  // no label
                            .object(["task": .string("ghost")]),  // no prompt — dropped
                        ]),
                    ]),
                    .object([  // no tasks at all — dropped entirely
                        "name": .string("empty"), "tasks": .array([]),
                    ]),
                    .object([
                        "name": .string("  implement  "),
                        "tasks": .array([
                            .object(["task": .string("build"), "prompt": .string("write the code")])
                        ]),
                    ]),
                ]),
                "sequences": .array([
                    .object([
                        "name": .string("  inspect-build-review  "),
                        "purpose": .string("ordered handoff"),
                        "tasks": .array([
                            .object([
                                "task": .string("inspect"),
                                "prompt": .string("find the cause"),
                            ]),
                            .object([
                                "task": .string("build"),
                                "prompt": .string("use the inspection to implement"),
                            ]),
                            .object([
                                "task": .string("review"),
                                "prompt": .string("review the implementation"),
                            ]),
                        ]),
                    ])
                ]),
            ]))

        #expect(call.plan == "first look, then build")
        #expect(call.batches.count == 2)
        // Unnamed batch is numbered by its position in the submitted plan.
        #expect(call.batches[0].name == "batch-1")
        #expect(call.batches[0].purpose == "research")
        #expect(call.batches[0].tasks.count == 2)
        #expect(call.batches[0].tasks[1].task == "Delegated task")
        // Names are trimmed, so the supervisor's later `nucleic_supervise {batch:"implement"}` matches.
        #expect(call.batches[1].name == "implement")
        #expect(call.batches[1].tasks.first?.prompt == "write the code")
        #expect(call.sequences.count == 1)
        #expect(call.sequences[0].name == "inspect-build-review")
        #expect(call.sequences[0].purpose == "ordered handoff")
        #expect(call.sequences[0].tasks.map(\.task) == ["inspect", "build", "review"])
        #expect(
            OrchestraPlanRequest(
                plan: call.plan, batches: call.batches, sequences: call.sequences
            ).allTasks.count == 6)
    }

    /// The dispatch ack tells the supervisor exactly what exists per batch — worker ids to track, and
    /// which tasks were rejected, so a partially-dispatched plan isn't silently short.
    @Test func planResultWireJSONReportsWorkersAndRejections() {
        let result = OrchestraPlanResult.dispatched(batches: [
            OrchestraDispatchedBatch(
                name: "explore",
                workers: [OrchestraDispatchedWorker(workerID: SessionID(rawValue: "w1"), task: "read")],
                rejected: [OrchestraRejectedTask(task: "bad", message: "prompt required")])
        ])
        let json = result.wireJSON()
        #expect(json.contains(#""total_spawned":1"#))
        #expect(json.contains(#""batch":"explore""#))
        #expect(json.contains(#""worker_id":"w1""#))
        #expect(json.contains(#""mode":"parallel""#))

        let sequence = OrchestraPlanResult.dispatched(batches: [
            OrchestraDispatchedBatch(
                name: "pipeline", mode: .sequence,
                workers: [
                    OrchestraDispatchedWorker(
                        workerID: SessionID(rawValue: "w2"), task: "build",
                        dependsOnWorkerID: SessionID(rawValue: "w1"))
                ])
        ]).wireJSON()
        #expect(sequence.contains(#""mode":"sequence""#))
        #expect(sequence.contains(#""depends_on_worker_id":"w1""#))
        #expect(json.contains(#""message":"prompt required""#))

        #expect(
            OrchestraPlanResult.denied(message: "nope").wireJSON()
                == #"{"denied":true,"message":"nope"}"#)
    }

    // MARK: - Cross-provider ask-user answers

}

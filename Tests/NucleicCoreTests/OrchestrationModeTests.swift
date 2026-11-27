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

    @Test func stillRecognizesLegacyUltracodeSentinel() {
        // Orchestra was renamed from "Ultracode"; a session persisted under the old token must
        // still resolve to the mode, not be sent to a backend verbatim.
        #expect(OrchestrationMode.isOrchestra("ultracode"))
        #expect(OrchestrationMode.isOrchestra("  Ultracode  "))
        #expect(OrchestrationMode.resolvedEffort("ultracode") == "xhigh")
    }

    @Test func resolvesOrchestraToXhigh() {
        // The sentinel never reaches a backend verbatim — it maps to its real effort level.
        #expect(OrchestrationMode.resolvedEffort("orchestra") == "xhigh")
        #expect(OrchestrationMode.resolvedEffort("Orchestra") == "xhigh")
    }

    // MARK: - Supervisor effort qualifier

    /// The supervisor's effort rides on the sentinel ("orchestra:max"). The load-bearing part is that
    /// it still reads as Orchestra — a qualified value that failed `isOrchestra` would silently drop
    /// the mode's tools and standing prompt.
    @Test func qualifiedSentinelStaysOrchestraAndCarriesItsEffort() {
        #expect(OrchestrationMode.isOrchestra("orchestra:max"))
        #expect(OrchestrationMode.isOrchestra("  Orchestra:MAX  "))  // trimmed, case-insensitive
        #expect(OrchestrationMode.resolvedEffort("orchestra:max") == "max")
        #expect(OrchestrationMode.resolvedEffort("orchestra:xhigh") == "xhigh")
        // The legacy sentinel takes a qualifier too, so an old session that gets re-saved is fine.
        #expect(OrchestrationMode.isOrchestra("ultracode:max"))
        #expect(OrchestrationMode.resolvedEffort("ultracode:max") == "max")
    }

    /// `xhigh` — what Orchestra always ran at — stores bare, so the default selection produces
    /// exactly the value it always did and nothing downstream sees a new shape.
    @Test func defaultSupervisorEffortStoresTheBareSentinel() {
        #expect(OrchestrationMode.qualifiedEffortSentinel("xhigh") == "orchestra")
        #expect(OrchestrationMode.qualifiedEffortSentinel(nil) == "orchestra")
        #expect(OrchestrationMode.qualifiedEffortSentinel("max") == "orchestra:max")
        // Round-trips: what we store resolves back to what was chosen.
        for effort in ["low", "medium", "high", "xhigh", "max"] {
            let stored = OrchestrationMode.qualifiedEffortSentinel(effort)
            #expect(OrchestrationMode.isOrchestra(stored))
            #expect(OrchestrationMode.resolvedEffort(stored) == effort)
        }
    }

    /// A qualifier that isn't a real effort resolves to xhigh rather than being forwarded — a
    /// hand-edited or future-versioned store value must never reach a backend as a bogus `--effort`.
    @Test func unknownQualifierFallsBackToXhigh() {
        #expect(OrchestrationMode.resolvedEffort("orchestra:bogus") == "xhigh")
        #expect(OrchestrationMode.resolvedEffort("orchestra:") == "xhigh")
        #expect(OrchestrationMode.qualifiedEffortSentinel("bogus") == "orchestra")
        // And a non-Orchestra effort that merely contains a colon is left alone.
        #expect(OrchestrationMode.isOrchestra("high:max") == false)
        #expect(OrchestrationMode.resolvedEffort("high:max") == "high:max")
    }

    // MARK: - Intelligent worker sentinel

    /// The Intelligent sentinel is not a SKU: it must be recognizable, and it must not be mistaken
    /// for a model (it is resolved to a real one before any spawn).
    @Test func intelligentWorkerSentinelIsRecognizedAndIsNotASKU() {
        #expect(OrchestrationMode.isIntelligentWorkerModel(OrchestrationMode.intelligentWorkerModel))
        #expect(OrchestrationMode.isIntelligentWorkerModel("  Nucleic-Intelligent  "))
        #expect(OrchestrationMode.isIntelligentWorkerModel("claude-sonnet-5-5") == false)
        #expect(OrchestrationMode.isIntelligentWorkerModel(nil) == false)
        // No provider claims it — which is exactly why it must never be passed through as `--model`.
        #expect(BackendID.forModel(OrchestrationMode.intelligentWorkerModel) == nil)
    }

    @Test func passesThroughRealEffortLevels() {
        for level in ["low", "medium", "high", "xhigh", "max"] {
            #expect(OrchestrationMode.resolvedEffort(level) == level)
        }
        #expect(OrchestrationMode.resolvedEffort(nil) == nil)
    }

    @Test func appendsRolePromptOnlyForAnOrchestraRole() {
        // No role: nothing to append when there's no environment guidance either.
        #expect(OrchestrationMode.combinedSystemPrompt(environment: nil, role: nil) == nil)
        // Supervisor → the consent text; worker → the worker briefing.
        #expect(
            OrchestrationMode.combinedSystemPrompt(environment: nil, role: .supervisor)
                == OrchestrationMode.consentPrompt)
        #expect(
            OrchestrationMode.combinedSystemPrompt(environment: nil, role: .worker)
                == OrchestrationMode.workerBriefing)
    }

    @Test func mergesEnvironmentGuidanceWithRolePrompt() {
        let environment = "Build environment: you are running inside a Linux container."
        // No role → only the environment guidance survives.
        #expect(
            OrchestrationMode.combinedSystemPrompt(environment: environment, role: nil) == environment)
        // Supervisor → both, environment first, consent as its own paragraph.
        #expect(
            OrchestrationMode.combinedSystemPrompt(environment: environment, role: .supervisor)
                == environment + "\n\n" + OrchestrationMode.consentPrompt)
        // Worker → environment first, briefing as its own paragraph.
        #expect(
            OrchestrationMode.combinedSystemPrompt(environment: environment, role: .worker)
                == environment + "\n\n" + OrchestrationMode.workerBriefing)
    }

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

    /// Orchestra's supervisor is a coordinator only. Even seemingly small discovery or execution
    /// work belongs to a worker; allowing the supervisor to "quickly" inspect or edit is enough to
    /// collapse the separation between the conductor and the agents doing the work.
    @Test func consentRequiresAllMeaningfulWorkToBeDelegated() {
        let consent = OrchestrationMode.consentPrompt.lowercased()

        #expect(consent.contains("delegate all meaningful execution"))
        for delegatedWork in [
            "research", "exploration", "reading or inspecting files", "running commands",
            "builds", "tests", "making edits", "implementation", "debugging", "verification",
            "review",
        ] {
            #expect(consent.contains(delegatedWork))
        }
        #expect(consent.contains("do not scout, research, inspect, or explore anything yourself"))
        #expect(consent.contains("there is no \"too trivial for a worker\" exception"))
        #expect(!consent.contains("a quick look yourself"))
        #expect(!consent.contains("handle it solo"))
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

    @Test func ordinaryChatsDoNotLoseProviderNativeSubagents() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "ordinary-native-tools"), worktree: "/repo",
            prompt: AgentInput(parts: []))

        let roles = NucleicToolEndpoint.nativeRolesToBlock(for: run, backend: .claudeCode)
        #expect(!roles.contains(.subagentSpawn))
        #expect(NativeSubagentPolicy.claudeLaunchArguments(blocking: roles).isEmpty)
        #expect(NativeSubagentPolicy.codexLaunchArguments(blocking: roles).isEmpty)
        #expect(NativeSubagentPolicy.grokLaunchArguments(blocking: roles).isEmpty)
    }

    // MARK: - Unattended hang policy

    /// Both Orchestra sides run with no one watching their transcript, so a confirmed-hung host
    /// command is reaped automatically instead of raising a Kill button nobody will press (see
    /// `ClaudeCodeBackend.reportHostStall`). The supervisor half is `orchestraActive`.
    @Test func supervisorRunsAreUnattended() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "orchestra-supervisor"), worktree: "/repo",
            prompt: AgentInput(parts: []), orchestraActive: true)

        #expect(run.isUnattendedOrchestraRun)
    }

    /// The worker half: a machine-spawned session is marked by its ask-supervisor handler, and runs
    /// at `xhigh` rather than the sentinel — so `orchestraActive` is false for it and the handler is
    /// the only thing that can identify it.
    @Test func spawnedWorkerRunsAreUnattended() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "orchestra-worker"), worktree: "/repo",
            prompt: AgentInput(parts: []), effort: "xhigh",
            orchestraActive: false,
            orchestraAskSupervisorHandler: { _ in .answered("carry on") })

        #expect(run.isUnattendedOrchestraRun)
    }

    /// An ordinary chat keeps the interactive alert — the user is right there to judge whether a
    /// quiet command is wedged or just slow, and killing it out from under them would be worse.
    @Test func ordinaryChatsKeepTheInteractiveHangAlert() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "ordinary-chat"), worktree: "/repo",
            prompt: AgentInput(parts: []))

        #expect(!run.isUnattendedOrchestraRun)
    }

    /// A chat that merely *spawns* blocking workers is still a chat the user is watching: the
    /// spawner handler alone must not flip the policy for the parent's own host commands.
    @Test func blockingWorkerParentIsStillAttended() {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "blocking-parent"), worktree: "/repo",
            prompt: AgentInput(parts: []),
            blockingWorkerSpawner: { _ in .denied(message: "not used") })

        #expect(!run.isUnattendedOrchestraRun)
    }

    /// The upgraded loop: take the user's request, clarify intent before committing, submit a batched
    /// delegation plan as a structured tool call, then act on batches as they land and re-plan.
    @Test func consentDirectsPlanFirstDelegationLoop() {
        let consent = OrchestrationMode.consentPrompt.lowercased()
        // Plan submission is the primary dispatch path, and it is a real tool call, not prose.
        #expect(consent.contains("nucleic_delegate_plan"))
        #expect(consent.contains("plan"))
        // Clarify *before* planning — the ordering is the point, not merely that asking is allowed.
        #expect(consent.contains("before you commit to a plan"))
        // Batches: groups whose results are consumed early, so the supervisor keeps working while the
        // rest of the fan-out runs.
        #expect(consent.contains("batch"))
        #expect(consent.contains("keep running"))
        // And the loop closes: supervise → act → plan → delegate, until nothing remains.
        #expect(consent.contains("re-plan"))
        #expect(consent.contains("no workers remain running"))
    }

    /// Fable 5.2 follows delegation-inviting text closely, so the supervisor prompt prices a worker
    /// before anything else about dispatch, asks for few end-to-end tasks, and makes verification
    /// waves the exception rather than a pattern to "lean on". The never-implement rule stays.
    @Test func consentPricesWorkersAndMakesVerificationWavesTheException() {
        let consent = OrchestrationMode.consentPrompt.lowercased()
        #expect(consent.contains("what a worker costs"))
        #expect(consent.contains("the number of workers you start is the main cost of this session"))
        #expect(consent.contains("plan the fewest workers the work allows"))
        #expect(consent.contains("whole coherent piece of work end to end"))
        #expect(consent.contains("verify where a mistake would be expensive, not by default"))
        #expect(consent.contains("give small related items to one worker together"))
        // The cost paragraph comes before the dispatch instructions it governs.
        let costAt = consent.range(of: "what a worker costs")?.lowerBound
        let planAt = consent.range(of: "then submit the plan with `nucleic_delegate_plan`")?.lowerBound
        #expect(costAt != nil && planAt != nil && costAt! < planAt!)
        // The old text that invited maximal fan-out and default verification waves is gone.
        #expect(!consent.contains("most exhaustive"))
        #expect(!consent.contains("lean on the quality patterns"))
        #expect(!consent.contains("inspect → design → implement → review"))
        // Delegation itself is unchanged: the supervisor still never does the work.
        #expect(consent.contains("delegate all meaningful execution"))
        #expect(consent.contains("there is no \"too trivial for a worker\" exception"))
    }

    /// Claude Code's compaction request follows "additional summarization instructions provided
    /// in the included context" under a `Compact Instructions` heading, and the appended prompt is
    /// part of that request's system prompt. Compaction can fire mid-run, so the section must keep
    /// the worker roster and tell the supervisor how to resume without dispatching work again.
    @Test func consentCarriesCompactInstructionsThatKeepTheWorkerRoster() {
        let consent = OrchestrationMode.consentPrompt
        #expect(consent.contains("\n# Compact instructions\n"))
        let section = consent.components(separatedBy: "# Compact instructions").last ?? ""
        for kept in ["you are the supervisor", "`worker_id`", "write scope", "the current plan",
                     "questions you have not answered", "the work still to dispatch"] {
            #expect(section.contains(kept))
        }
        #expect(section.contains("dispatch nothing it lists as running or done"))
        #expect(section.contains("`nucleic_supervise`"))
    }

    /// Fable 5.2 prompting: rules at normal volume with their reasons, short headed sections, and a
    /// final report written for a reader who saw none of the workers' transcripts.
    @Test func consentIsWrittenAtNormalVolumeWithReasons() {
        let consent = OrchestrationMode.consentPrompt
        for shouted in ["SUPERVISOR", "Delegate ALL", "NEVER", "THE SAME", "THIS chat",
                        "BEFORE you", "REFUSED"] {
            #expect(!consent.contains(shouted))
        }
        // The never-implement rule carries its reasons.
        #expect(consent.contains("This chat holds the file locks for every worker"))
        #expect(consent.contains("paid for again on every later turn"))
        // The synthesis is written for a low-context reader.
        #expect(consent.contains("# Reporting to the user"))
        #expect(consent.contains("lead with the outcome"))
    }

    /// The supervisor treats a worker's own build-and-test as its verification, so the worker is
    /// asked to run them and say what they showed.
    @Test func workerBriefingAsksForItsOwnVerificationInTheReply() {
        let briefing = OrchestrationMode.workerBriefing.lowercased()
        #expect(briefing.contains("build and test what you changed"))
        #expect(briefing.contains("say in the reply what you ran and what it showed"))
    }

    /// Re-binding a worker grows a chat that already holds its whole task, so even a same-task
    /// re-bind needs a strong reason; a freshly briefed worker is the default follow-up.
    @Test func consentDiscouragesRebindingWithoutStrongReason() {
        let consent = OrchestrationMode.consentPrompt.lowercased()
        #expect(consent.contains("only with a strong, specific reason"))
        #expect(consent.contains("context limit"))
        #expect(consent.contains("the default for any follow-up, including one on the same task, is a fresh worker"))
        #expect(consent.contains("do not re-bind the same worker again and again"))
        // The old wording offered routine follow-ups as a reason to re-bind.
        #expect(!consent.contains("its patch broke the build"))
    }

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

    /// A plan with nothing delegable yields no batches, which the app reports as a denial rather than
    /// letting the supervisor wait on workers that were never created.
    @Test func planParsingYieldsNoBatchesForAnEmptyPlan() {
        #expect(MCPApprovalServer.parsePlanCall(.object([:])).batches.isEmpty)
        #expect(MCPApprovalServer.parsePlanCall(.object([:])).sequences.isEmpty)
        #expect(
            MCPApprovalServer.parsePlanCall(
                .object(["plan": .string("hmm"), "batches": .array([])])
            ).batches.isEmpty)
        // A sequences-only plan is valid; array order is its dependency graph.
        #expect(
            MCPApprovalServer.parsePlanCall(
                .object([
                    "sequences": .array([
                        .object([
                            "tasks": .array([
                                .object(["prompt": .string("first")]),
                                .object(["prompt": .string("second")]),
                            ])
                        ])
                    ])
                ])
            ).sequences.first?.name == "sequence-1")
        // Whitespace-only prompts are not work.
        #expect(
            MCPApprovalServer.parsePlanCall(
                .object([
                    "batches": .array([
                        .object([
                            "name": .string("b"),
                            "tasks": .array([.object(["prompt": .string("   ")])]),
                        ])
                    ])
                ])
            ).batches.isEmpty)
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

    /// The user's picks come back inside the approval decision's `updatedInput` (the same channel the
    /// Claude CLI expects), keyed by exact question text: a string for single-select, an array for
    /// multi-select. Unanswered questions are omitted rather than reported as empty picks.
    @Test func askUserAnswersReadsSingleAndMultiSelectPicks() {
        let questions = AskUserQuestion.questions(
            from: .object([
                "questions": .array([
                    .object([
                        "question": .string("Which backend?"),
                        "options": .array([
                            .object(["label": .string("Claude")]),
                            .object(["label": .string("Codex")]),
                        ]),
                    ]),
                    .object([
                        "question": .string("Which features?"),
                        "multiSelect": .bool(true),
                        "options": .array([
                            .object(["label": .string("Batches")]),
                            .object(["label": .string("Plans")]),
                        ]),
                    ]),
                    .object([
                        "question": .string("Skipped?"),
                        "options": .array([.object(["label": .string("A")])]),
                    ]),
                ])
            ]))!

        let answers = ClaudeCodeBackend.askUserAnswers(
            from: .object([
                "answers": .object([
                    "Which backend?": .string("Codex"),
                    "Which features?": .array([.string("Batches"), .string("Plans")]),
                    "Skipped?": .string(""),
                ])
            ]),
            questions: questions)

        // Order follows the questions as asked, not the dictionary's.
        #expect(answers.count == 2)
        #expect(answers[0].question == "Which backend?")
        #expect(answers[0].labels == ["Codex"])
        #expect(answers[1].labels == ["Batches", "Plans"])
    }

    /// No `answers` object at all (the user allowed the card without choosing) reads as no answers, so
    /// the caller reports `declined` and the agent proceeds instead of acting on a phantom choice.
    @Test func askUserAnswersIsEmptyWithoutRecordedSelections() {
        let questions = AskUserQuestion.questions(
            from: .object([
                "questions": .array([
                    .object([
                        "question": .string("Go?"),
                        "options": .array([.object(["label": .string("Yes")])]),
                    ])
                ])
            ]))!
        #expect(ClaudeCodeBackend.askUserAnswers(from: .object([:]), questions: questions).isEmpty)
        #expect(
            ClaudeCodeBackend.askUserAnswers(
                from: .object(["answers": .object([:])]), questions: questions
            ).isEmpty)
    }

    /// The result the model reads: answered carries both keyed and positional forms; a declined card
    /// says so explicitly so the agent knows to fall back to its own judgment.
    @Test func askUserResultWireJSONShape() {
        #expect(
            AskUserResult.answered(answers: [(question: "Go?", labels: ["Yes"])]).wireJSON()
                == #"{"answered":[{"labels":["Yes"],"question":"Go?"}],"answers":{"Go?":"Yes"},"ok":true}"#)
        let declined = AskUserResult.declined(message: "dismissed").wireJSON()
        #expect(declined.contains(#""declined":true"#))
        #expect(declined.contains(#""ok":false"#))
        let unavailable = AskUserResult.unavailable(message: "no user").wireJSON()
        #expect(unavailable.contains(#""user_unavailable":true"#))
    }

    @Test func workerBriefingFramesWorkerRoleAndUpwardChannel() {
        let briefing = OrchestrationMode.workerBriefing.lowercased()
        #expect(briefing.contains("worker"))
        #expect(briefing.contains("supervisor"))
        // Workers reach up via nucleic_ask_supervisor and must NOT try to reach the user directly.
        #expect(briefing.contains("nucleic_ask_supervisor"))
        #expect(briefing.contains("do not use `askuserquestion`"))
    }
}

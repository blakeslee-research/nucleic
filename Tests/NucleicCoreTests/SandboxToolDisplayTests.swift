import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// `SandboxToolDisplay` is what stands between the user and a raw `mcp__nucleic__mac_vm_exec`
/// row: it turns Nucleic's own VM/container tools into a label, a working-row gerund, a summary
/// verb, and a parsed one-line body. These tests pin the parsing (so a schema change that moves
/// an argument shows up as a failing test rather than a silently blank row) and the fall-through
/// to nil for tools this file does not speak for.
@Suite("Sandbox tool display")
struct SandboxToolDisplayTests {

    // MARK: - Names

    /// Both the qualified MCP name and the bare tool name must resolve — backends differ in
    /// which form they record on the transcript, and a miss would print the wire name.
    @Test func resolvesQualifiedAndBareNames() {
        #expect(SandboxToolDisplay.label(for: "mcp__nucleic__mac_vm_exec") == "macOS VM")
        #expect(SandboxToolDisplay.label(for: "mac_vm_exec") == "macOS VM")
        #expect(SandboxToolDisplay.label(for: "mcp__nucleic__linux_container") == "Linux container")
    }

    /// Tools outside this file's remit fall through to nil so their callers keep the existing
    /// generic rendering — this is the guard against the pretty path swallowing everything.
    @Test func unrelatedToolsFallThrough() {
        #expect(SandboxToolDisplay.label(for: "Read") == nil)
        #expect(SandboxToolDisplay.gerund(for: "Read") == nil)
        #expect(SandboxToolDisplay.icon(for: "mcp__nucleic__host_exec") == nil)
        #expect(SandboxToolDisplay.detail(for: "Bash", input: .object(["command": .string("ls")])) == nil)
    }

    /// The shell tool keeps Claude Code's `Bash` wire name — every matcher in the app still
    /// switches on it — but the shell it actually runs is hydrashell, so the *label* is the one place
    /// that rename happens. `detail` stays nil above: the transcript's own `case "Bash"` body
    /// rendering owns that row, and this file must not start competing for it.
    @Test func shellToolReadsAsHydrashell() {
        #expect(SandboxToolDisplay.label(for: "Bash") == "hash")
        #expect(SandboxToolDisplay.label(for: "BashOutput") == "hash output")
        #expect(SandboxToolDisplay.gateLabel(for: "Bash") == "hash")
    }

    /// The working-row line names where the work is happening, and distinguishes the two OSes —
    /// "a macOS VM" and "a Linux container" are the whole point of the substitution.
    @Test func gerundsNameTheEnvironment() {
        #expect(SandboxToolDisplay.gerund(for: "mac_vm_exec") == "Running on a macOS VM…")
        #expect(SandboxToolDisplay.gerund(for: "linux_vm_exec") == "Running on a Linux VM…")
        #expect(SandboxToolDisplay.gerund(for: "linux_container") == "Running in a Linux container…")
        #expect(SandboxToolDisplay.gerund(for: "mac_vm_computer") == "Operating a macOS VM…")
    }

    /// An approval names the tool it gates, so `gateLabel` must never go nil and never invent a
    /// friendly name: a tool we know reads as its label, and one we don't keeps its own identifier
    /// with only the `mcp__nucleic__` transport prefix dropped.
    @Test func gateLabelNamesEveryToolWithoutInventing() {
        #expect(SandboxToolDisplay.gateLabel(for: "mcp__nucleic__mac_vm_exec") == "macOS VM")
        #expect(SandboxToolDisplay.gateLabel(for: "mcp__nucleic__host_exec") == "host_exec")
        #expect(SandboxToolDisplay.gateLabel(for: "Read") == "Read")
    }

    // MARK: - Bodies

    /// An exec call reads as a shell line; the summary form drops the `$` because the family
    /// verb ("Ran on a macOS VM") already supplies that framing.
    @Test func execRendersAsShellLine() {
        let input = JSONValue.object(["command": .string("swift build"), "reason": .string("Xcode")])
        #expect(SandboxToolDisplay.detail(for: "mac_vm_exec", input: input) == "$ swift build")
        #expect(SandboxToolDisplay.summaryItem(for: "mac_vm_exec", input: input) == "swift build")
    }

    /// A multi-line command collapses onto one line — a heredoc would otherwise blow out a row
    /// sized for a single line of text.
    @Test func multiLineCommandCollapses() {
        let input = JSONValue.object(["command": .string("swift build\nswift test")])
        #expect(SandboxToolDisplay.detail(for: "linux_vm_exec", input: input) == "$ swift build ⏎ swift test")
    }

    /// Computer-use actions parse per verb: a click carries its point, `type` its quoted text,
    /// `launch_app` its app, and a no-argument action stands alone.
    @Test func computerActionsParsePerVerb() {
        func detail(_ input: JSONValue) -> String? {
            SandboxToolDisplay.detail(for: "mac_vm_computer", input: input)
        }
        #expect(detail(.object(["action": .string("left_click"), "x": .number(120), "y": .number(400)]))
            == "left click (120, 400)")
        #expect(detail(.object(["action": .string("type"), "text": .string("hello")])) == "type “hello”")
        #expect(detail(.object(["action": .string("launch_app"), "text": .string("Xcode")]))
            == "launch app Xcode")
        #expect(detail(.object(["action": .string("screenshot")])) == "screenshot")
        #expect(detail(.object(["action": .string("scroll"), "scroll_direction": .string("down"),
                                "scroll_amount": .number(3)])) == "scroll down 3")
        // `ax_` means nothing to a reader, so the accessibility verbs expand rather than pass through.
        #expect(detail(.object(["action": .string("ax_dump")])) == "accessibility dump")
        #expect(detail(.object(["action": .string("ax_press"), "ref": .string("btn-7")])) == "press btn-7")
        // `open_browser` shows where it lands: the URL when there is one, the browser otherwise.
        #expect(detail(.object(["action": .string("open_browser"), "text": .string("chrome")]))
            == "open browser chrome")
        #expect(detail(.object(["action": .string("open_browser"), "text": .string("chrome"),
                                "url": .string("http://localhost:3000")]))
            == "open browser http://localhost:3000")
    }

    /// A click whose coordinates are missing still names the action rather than going blank.
    @Test func computerActionSurvivesMissingCoordinates() {
        #expect(SandboxToolDisplay.detail(for: "linux_vm_computer",
                                          input: .object(["action": .string("double_click")]))
            == "double click")
    }

    /// A batch reads as its length plus its leading verbs — what the sequence does, without
    /// unrolling every step's coordinates into the row.
    @Test func batchSummarizesStepCountAndVerbs() {
        let steps = JSONValue.array([
            .object(["action": .string("left_click"), "x": .number(1), "y": .number(2)]),
            .object(["action": .string("type"), "text": .string("hi")]),
            .object(["action": .string("key"), "text": .string("Return")]),
            .object(["action": .string("screenshot")]),
        ])
        #expect(SandboxToolDisplay.detail(for: "mac_vm_computer_batch", input: .object(["steps": steps]))
            == "4 steps — left click, type, key…")
    }

    /// A container op shows the field that op actually uses: the command for `exec`, the image
    /// for `create`, and nothing extra for `list`.
    @Test func containerOpShowsTheRelevantArgument() {
        func detail(_ input: JSONValue) -> String? {
            SandboxToolDisplay.detail(for: "linux_container", input: input)
        }
        #expect(detail(.object(["op": .string("exec"), "name": .string("c1"),
                                "command": .string("npm test")])) == "exec — $ npm test")
        #expect(detail(.object(["op": .string("create"), "image": .string("node:22")]))
            == "create — node:22")
        #expect(detail(.object(["op": .string("list")])) == "list")
    }

    /// A lifecycle op reads as an action taken on the VM, so "status" doesn't look like a state
    /// label and "kill" doesn't read as a bare verb with no object.
    @Test func controlOpsReadAsPhrases() {
        #expect(SandboxToolDisplay.detail(for: "mac_vm_control", input: .object(["op": .string("suspend")]))
            == "suspend")
        #expect(SandboxToolDisplay.detail(for: "linux_vm_control", input: .object(["op": .string("status")]))
            == "check status")
        #expect(SandboxToolDisplay.detail(for: "mac_vm_control", input: .object(["op": .string("kill")]))
            == "delete and reset")
    }

    /// The operator hand-off shows the instructions — what the user is being asked to do — not
    /// the reason, which justifies the call rather than describing it.
    @Test func operatorHandoffShowsInstructions() {
        let input = JSONValue.object([
            "instructions": .string("Solve the CAPTCHA in Safari"),
            "reason": .string("needs a human"),
        ])
        #expect(SandboxToolDisplay.detail(for: "mac_vm_request_operator", input: input)
            == "Solve the CAPTCHA in Safari")
    }

    /// `mac_vm_clear_notifications` takes no arguments, so it must yield nil rather than an
    /// empty-JSON body hanging off its label.
    @Test func argumentlessToolHasNoBody() {
        #expect(SandboxToolDisplay.detail(for: "mac_vm_clear_notifications", input: .object([:])) == nil)
    }

    // MARK: - Summary lines

    /// The tool-block headline buckets these calls under a verb that says where they ran, rather
    /// than under the raw wire name the default branch would use as both key and verb.
    @Test func familyVerbsNameTheEnvironment() {
        #expect(HeuristicSummary.actionDescription(
            ToolCall(toolCallID: "1", name: "mcp__nucleic__mac_vm_exec",
                     input: .object(["command": .string("swift test")])))
            == "ran on a macOS VM `swift test`")
    }

    // MARK: - Orchestra

    /// The orchestra tools are the ones a user is most likely to meet as raw wire names — a turn
    /// that fans out spends most of its time inside them — so each gets a name and a line that
    /// says what the session is doing, in both the qualified and bare forms.
    @Test func orchestraToolsReadAsDelegation() {
        #expect(SandboxToolDisplay.label(for: "mcp__nucleic__nucleic_supervise")
            == "Supervising subagents")
        #expect(SandboxToolDisplay.label(for: "nucleic_delegate_plan") == "Delegation plan")
        #expect(SandboxToolDisplay.label(for: "nucleic_worker") == "Subagent")
        #expect(SandboxToolDisplay.label(for: "nucleic_reply_to_worker") == "Reply to subagent")
        #expect(SandboxToolDisplay.label(for: "nucleic_ask_supervisor") == "Question for supervisor")
    }

    /// The spawn's pre-rename wire name is still recorded in every transcript written before the
    /// Workers rename, so it must present exactly like the current one — otherwise reopening an
    /// old chat turns its gold rows back into raw `mcp__nucleic__…` names.
    @Test func legacySpawnNamePresentsLikeTheCurrentOne() {
        #expect(SandboxToolDisplay.label(for: "nucleic_subagent") == "Subagent")
        #expect(SandboxToolDisplay.label(for: "mcp__nucleic__nucleic_subagent") == "Subagent")
        #expect(SandboxToolDisplay.gerund(for: "nucleic_subagent") == "Delegating to a subagent…")
        #expect(SandboxToolDisplay.icon(for: "nucleic_subagent")
            == SandboxToolDisplay.icon(for: "nucleic_worker"))
        #expect(SandboxToolDisplay.family(for: "nucleic_subagent")?.key
            == SandboxToolDisplay.family(for: "nucleic_worker")?.key)
        #expect(SandboxToolDisplay.handles("mcp__nucleic__nucleic_subagent"))
    }

    /// The status line's whole job here is to explain a session that looks idle: it's blocked on
    /// its workers, not stuck.
    @Test func orchestraGerundsNameTheWait() {
        #expect(SandboxToolDisplay.gerund(for: "mcp__nucleic__nucleic_supervise")
            == "Waiting on subagents…")
        #expect(SandboxToolDisplay.gerund(for: "nucleic_worker") == "Delegating to a subagent…")
        #expect(SandboxToolDisplay.gerund(for: "mcp__nucleic__nucleic_delegate_plan")
            == "Delegating a plan to subagents…")
    }

    /// A spawn shows the worker's task label, not its (long) prompt; a supervise call names the
    /// scope it's draining even when it has no arguments at all.
    @Test func orchestraDetailsShowTheAssignment() {
        let spawn = JSONValue.object([
            "task": .string("Audit the parser"),
            "prompt": .string("A very long prompt the card body owns"),
        ])
        #expect(SandboxToolDisplay.detail(for: "nucleic_worker", input: spawn)
            == "Audit the parser")
        #expect(SandboxToolDisplay.detail(for: "nucleic_subagent", input: spawn)
            == "Audit the parser")
        #expect(SandboxToolDisplay.detail(for: "nucleic_supervise", input: .object([:]))
            == "all subagents")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_supervise", input: .object(["batch": .string("api")]))
            == "batch api")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_ask_supervisor",
            input: .object(["question": .string("Which schema wins?")]))
            == "Which schema wins?")
    }

    /// A plan's shape distinguishes parallel batches from ordered dependency sequences. The prose
    /// is the fallback for a plan that carries no work groups.
    @Test func planDetailCountsTheFanOut() {
        func batch(_ name: String, _ tasks: Int) -> JSONValue {
            .object([
                "name": .string(name),
                "tasks": .array((0..<tasks).map { _ in .object(["task": .string("t")]) }),
            ])
        }
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_delegate_plan",
            input: .object(["plan": .string("Split the audit"),
                            "batches": .array([batch("a", 4), batch("b", 3)])]))
            == "7 tasks · 2 batches")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_delegate_plan",
            input: .object([
                "batches": .array([batch("parallel", 2)]),
                "sequences": .array([batch("pipeline", 3)]),
            ])) == "5 tasks · 1 batch · 1 sequence")
        // One batch needs no wave count, and one task must not read as "1 tasks".
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_delegate_plan", input: .object(["batches": .array([batch("a", 1)])]))
            == "1 task")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_delegate_plan", input: .object(["plan": .string("Split the audit")]))
            == "Split the audit")
    }

    // MARK: - The rest of Nucleic's own tools

    /// Asking the human is the other half of `nucleic_ask_supervisor` — a supervisor relays a
    /// worker's question through it — and it parks the turn the same way, so it needs the same
    /// "nothing is moving until someone answers" line rather than a generic "Running…".
    @Test func askUserReadsAsAWaitOnTheHuman() {
        #expect(SandboxToolDisplay.label(for: "mcp__nucleic__nucleic_ask_user") == "Question for you")
        #expect(SandboxToolDisplay.gerund(for: "nucleic_ask_user") == "Waiting on your answer…")
        #expect(SandboxToolDisplay.family(for: "nucleic_ask_user")?.verb == "Asked you")
    }

    /// The question itself, dug out of the nested `questions` array a generic renderer would print
    /// as "1 item". Several questions arrive as one prompt, so the first leads and the rest are
    /// counted rather than run together.
    @Test func askUserDetailShowsTheQuestion() {
        func question(_ text: String) -> JSONValue {
            .object(["question": .string(text), "header": .string("h")])
        }
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_ask_user", input: .object(["questions": .array([question("Ship it?")])]))
            == "Ship it?")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_ask_user",
            input: .object(["questions": .array([question("Ship it?"), question("Which branch?")])]))
            == "Ship it? (+1 more)")
        #expect(SandboxToolDisplay.detail(for: "nucleic_ask_user", input: .object([:])) == nil)
    }

    /// Broadcasting on a topic and addressing one session on one host are different acts, so the
    /// destination leads the line — with the body behind it, since "sent a mesh message" alone says
    /// nothing about what was sent.
    @Test func meshSendShowsDestinationThenBody() {
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_send_message",
            input: .object(["topic": .string("deploys"), "body": .string("build green")]))
            == "#deploys — build green")
        #expect(SandboxToolDisplay.detail(
            for: "mcp__nucleic__nucleic_send_message",
            input: .object(["to": .string("studio"), "session": .string("s-1"),
                            "body": .string("take over")]))
            == "studio/s-1 — take over")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_send_message", input: .object(["body": .string("hello")])) == "hello")
    }

    /// A wait scoped to a topic is a different wait from one for anything addressed to this session,
    /// and this line is the only place that distinction shows — an argumentless call must not go
    /// blank and read as the scoped one.
    @Test func meshWaitNamesItsScope() {
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_wait_for_message", input: .object(["topic": .string("deploys")]))
            == "#deploys")
        #expect(SandboxToolDisplay.detail(for: "nucleic_wait_for_message", input: .object([:]))
            == "any message")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_subscribe_topic", input: .object(["topic": .string("deploys")]))
            == "#deploys")
        #expect(SandboxToolDisplay.gerund(for: "nucleic_wait_for_message")
            == "Waiting for a mesh message…")
    }

    /// A monitor is named by the label its events will arrive under; the source is the fallback for
    /// a call that didn't supply one, and a WebSocket watch has no `command` to fall back to at all.
    @Test func monitorShowsWhatItWatches() {
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_monitor",
            input: .object(["description": .string("errors in deploy.log"),
                            "command": .string("tail -f deploy.log")]))
            == "errors in deploy.log")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_monitor", input: .object(["command": .string("tail -f deploy.log")]))
            == "$ tail -f deploy.log")
        #expect(SandboxToolDisplay.detail(
            for: "mcp__nucleic__nucleic_monitor",
            input: .object(["ws": .object(["url": .string("wss://ci.example/stream")])]))
            == "wss://ci.example/stream")
        // Arming returns at once — the watch outlives the turn — so this is not phrased as a wait.
        #expect(SandboxToolDisplay.gerund(for: "nucleic_monitor") == "Arming a monitor…")
    }

    // MARK: - Project knowledge

    /// The knowledge quartet is named in both forms like every other tool. Spelled as wire names
    /// here, the way the other tools' assertions are, so a constant renamed out from under the
    /// display layer still fails this test.
    @Test func knowledgeToolsReadAsProjectKnowledge() {
        #expect(SandboxToolDisplay.label(for: "mcp__nucleic__nucleic_knowledge_search")
            == "Search project knowledge")
        #expect(SandboxToolDisplay.label(for: "nucleic_knowledge_get") == "Read project knowledge")
        #expect(SandboxToolDisplay.label(for: "nucleic_knowledge_add") == "Add project knowledge")
        #expect(SandboxToolDisplay.label(for: "nucleic_knowledge_edit") == "Edit project knowledge")
        #expect(SandboxToolDisplay.gerund(for: "nucleic_knowledge_search")
            == "Searching project knowledge…")
        #expect(SandboxToolDisplay.gerund(for: "mcp__nucleic__nucleic_knowledge_add")
            == "Adding to project knowledge…")
        #expect(SandboxToolDisplay.icon(for: "nucleic_knowledge_get")
            == "point.3.connected.trianglepath.dotted")
    }

    /// All four share one bucket the way `Edit`/`MultiEdit` do, so a turn that searches, reads and
    /// then writes back reads as one run against one store rather than four unrelated families.
    @Test func knowledgeToolsShareOneFamily() {
        let keys = ["nucleic_knowledge_search", "nucleic_knowledge_get", "nucleic_knowledge_add",
                    "nucleic_knowledge_edit"].compactMap { SandboxToolDisplay.family(for: $0)?.key }
        #expect(keys == ["knowledge", "knowledge", "knowledge", "knowledge"])
        #expect(SandboxToolDisplay.family(for: "nucleic_knowledge_add")?.verb
            == "Added project knowledge")
    }

    /// Each of the four surfaces the argument that says what the call does: the query (with the
    /// documented empty-query overview named rather than left blank), the entities asked for, and —
    /// for the writes, whose payload is arrays — how much is being written.
    @Test func knowledgeDetailsShowTheSubject() {
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_search", input: .object(["query": .string("retry policy")]))
            == "retry policy")
        // An absent or blank query is the overview request, not a malformed search.
        #expect(SandboxToolDisplay.detail(for: "nucleic_knowledge_search", input: .object([:]))
            == "overview")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_search", input: .object(["query": .string("  ")])) == "overview")
        #expect(SandboxToolDisplay.detail(
            for: "mcp__nucleic__nucleic_knowledge_get",
            input: .object(["names": .array([.string("Retry policy"), .string("Backoff")])]))
            == "Retry policy, Backoff")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_get", input: .object([:])) == nil)
        // Observations nested under an entity count too, so a nested add doesn't read as writing none.
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_add",
            input: .object([
                "entities": .array([
                    .object(["name": .string("Retry policy"),
                             "observations": .array([.string("o1"), .string("o2")])]),
                    .object(["name": .string("Backoff")]),
                ]),
                "relations": .array([.object(["from": .string("a"), "to": .string("b")])]),
            ]))
            == "2 entities, 2 observations, 1 relation")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_add",
            input: .object(["anchors": .array([.object(["path": .string("a.swift")])])]))
            == "1 anchor")
        // Anchors nested under an entity are the only place the tool schema puts them, so they have
        // to count — and they add to any top-level bucket rather than replacing it.
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_add",
            input: .object([
                "entities": .array([
                    .object(["name": .string("Retry policy"),
                             "anchors": .array([
                                .object(["path": .string("a.swift")]),
                                .object(["path": .string("b.swift")]),
                             ])]),
                    .object(["name": .string("Backoff"),
                             "anchors": .array([.object(["path": .string("c.swift")])])]),
                ]),
                "anchors": .array([.object(["path": .string("d.swift")])]),
            ]))
            == "2 entities, 4 anchors")
        #expect(SandboxToolDisplay.detail(for: "nucleic_knowledge_add", input: .object([:])) == nil)
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_edit",
            input: .object(["renames": .array([.object(["from": .string("a")])]),
                            "delete_observations": .array([.string("o1"), .string("o2")])]))
            == "3 operations")
        #expect(SandboxToolDisplay.detail(
            for: "nucleic_knowledge_edit",
            input: .object(["renames": .array([.object(["from": .string("a")])])]))
            == "1 operation")
        #expect(SandboxToolDisplay.detail(for: "nucleic_knowledge_edit", input: .object([:])) == nil)
    }

    /// The backstop against a new tool shipping as a raw `mcp__nucleic__…` row: every tool the
    /// approval server advertises must have all four presentations. `approve` is excluded (it is the
    /// gate itself, never rendered as a call) and so is `host_exec`, which has its own card.
    @Test func everyAdvertisedToolIsNamed() {
        let tools = [
            MCPApprovalServer.qualifiedMacVMExecToolName,
            MCPApprovalServer.qualifiedMacVMControlToolName,
            MCPApprovalServer.qualifiedMacVMComputerToolName,
            MCPApprovalServer.qualifiedMacVMComputerBatchToolName,
            MCPApprovalServer.qualifiedMacVMClearNotificationsToolName,
            MCPApprovalServer.qualifiedMacVMOperatorToolName,
            MCPApprovalServer.qualifiedLinuxVMExecToolName,
            MCPApprovalServer.qualifiedLinuxVMControlToolName,
            MCPApprovalServer.qualifiedLinuxVMComputerToolName,
            MCPApprovalServer.qualifiedLinuxVMComputerBatchToolName,
            MCPApprovalServer.qualifiedLinuxContainerToolName,
            MCPApprovalServer.qualifiedOrchestraWorkerToolName,
            MCPApprovalServer.qualifiedOrchestraPlanToolName,
            MCPApprovalServer.qualifiedOrchestraSuperviseToolName,
            MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName,
            MCPApprovalServer.qualifiedOrchestraAskSupervisorToolName,
            MCPApprovalServer.qualifiedAskUserToolName,
            MCPApprovalServer.qualifiedPlanReviewToolName,
            MCPApprovalServer.qualifiedMeshSendMessageToolName,
            MCPApprovalServer.qualifiedMeshSubscribeTopicToolName,
            MCPApprovalServer.qualifiedMeshWaitForMessageToolName,
            MCPApprovalServer.qualifiedMonitorToolName,
            MCPApprovalServer.qualifiedCopyArtifactToolName,
            MCPApprovalServer.qualifiedKnowledgeSearchToolName,
            MCPApprovalServer.qualifiedKnowledgeGetToolName,
            MCPApprovalServer.qualifiedKnowledgeAddToolName,
            MCPApprovalServer.qualifiedKnowledgeEditToolName,
        ]
        for tool in tools {
            #expect(SandboxToolDisplay.label(for: tool) != nil, "\(tool) has no label")
            #expect(SandboxToolDisplay.gerund(for: tool) != nil, "\(tool) has no gerund")
            #expect(SandboxToolDisplay.family(for: tool) != nil, "\(tool) has no summary verb")
            #expect(SandboxToolDisplay.icon(for: tool) != nil, "\(tool) has no icon")
            // And the bare form resolves too, since backends differ in which they record.
            #expect(SandboxToolDisplay.handles(SandboxToolDisplay.bareName(tool)))
        }
    }

    /// Family keys are what group a run of calls into one headline — two tools sharing a key by
    /// accident would silently merge unrelated work under one verb. (`nucleic_worker` shares
    /// `Task`'s bucket on purpose, and the four knowledge tools share one of their own; both
    /// pairings are pinned by their own tests, so only one knowledge tool stands in here.)
    @Test func familyKeysAreDistinct() {
        let keys = [
            "mac_vm_exec", "mac_vm_control", "mac_vm_computer", "mac_vm_clear_notifications",
            "mac_vm_request_operator", "linux_vm_exec", "linux_vm_control", "linux_vm_computer",
            "linux_container", "nucleic_delegate_plan", "nucleic_supervise",
            "nucleic_reply_to_worker", "nucleic_ask_supervisor", "nucleic_ask_user",
            "nucleic_review_plan",
            "nucleic_send_message", "nucleic_subscribe_topic", "nucleic_wait_for_message",
            "nucleic_monitor",
            "copy_artifact",
            "nucleic_knowledge_search",
        ].compactMap { SandboxToolDisplay.family(for: $0)?.key }
        #expect(Set(keys).count == keys.count)
    }

    /// A worker spawn shares `Task`'s summary bucket and verb, so a turn that delegates both ways
    /// still reads as one run of delegated work rather than two unrelated families. The verb stays
    /// the `Task` path's wording because the bucket is shared — a mixed run can't claim either
    /// word exclusively.
    @Test func spawnSharesTheSubagentFamily() {
        #expect(SandboxToolDisplay.family(for: "nucleic_worker")?.key == "task")
        #expect(SandboxToolDisplay.family(for: "nucleic_worker")?.verb
            == HeuristicSummary.subagentVerb)
        #expect(HeuristicSummary.actionDescription(
            ToolCall(toolCallID: "1", name: "mcp__nucleic__nucleic_worker",
                     input: .object(["task": .string("Audit the parser")])))
            == "ran a subagent `Audit the parser`")
    }
}

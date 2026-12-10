import Foundation
import HydrangeaProtocol

/// Presentation for Nucleic's own sandbox-escape tools — the macOS/Linux VM pair, their
/// computer-use siblings, and `linux_container` — plus the shell tool, whose wire name is
/// still Claude Code's `Bash` but which runs hydrashell (the Hydrangea agent shell, see `docs/HYDRASHELL.md`)
/// on every surface we control. The rename lives here rather than at the match sites so the
/// wire vocabulary stays exactly what the backends emit and only the *presentation* moves.
///
/// These arrive over MCP under their wire names (`mcp__nucleic__mac_vm_exec`, …), which is
/// what the transcript and the working-row would otherwise print verbatim: a double-underscored
/// identifier that reads as plumbing rather than as "the agent is building on a Mac". Every
/// surface that shows one of these calls — the status line, the tool card headline, the
/// tool-block summary lines — routes its label through here so the same call reads the same way
/// everywhere, and so a new tool is named in exactly one place.
///
/// The Orchestra tools (`nucleic_worker`, `nucleic_delegate_plan`, `nucleic_supervise`, …) ride
/// along for the same reason: they arrive over the same MCP prefix, and a status line reading
/// "Running mcp__nucleic__nucleic_supervise…" says nothing about the fact that the session is
/// blocked waiting on its workers. The same goes for the rest of Nucleic's own tool surface that
/// arrives this way — asking the user a question, the mesh messaging trio, and `nucleic_monitor` —
/// so that every tool advertised by ``MCPApprovalServer`` has a name here rather than only the
/// ones that happen to escape the sandbox.
///
/// `host_exec` is deliberately absent: it already has bespoke phrasing and a structured card of
/// its own (``HostExecToolCard``), and folding it in here would fight that.
public enum SandboxToolDisplay {

    /// The MCP prefix every Nucleic tool is advertised under. Transcripts from backends that
    /// record the qualified name carry it; ones that record the bare tool name don't, so every
    /// lookup below matches on the stripped form.
    private static let mcpPrefix = "mcp__nucleic__"

    /// The bare tool name — `mcp__nucleic__mac_vm_exec` → `mac_vm_exec` — so callers can pass
    /// whichever form their backend recorded.
    public static func bareName(_ toolName: String) -> String {
        toolName.hasPrefix(mcpPrefix) ? String(toolName.dropFirst(mcpPrefix.count)) : toolName
    }

    /// Whether this is one of the tools this file speaks for. Callers use it to decide between
    /// the pretty path and their existing generic fallback.
    public static func handles(_ toolName: String) -> Bool {
        label(for: toolName) != nil
    }

    // MARK: - Names

    /// The human label that replaces the raw tool name in a card headline — "macOS VM",
    /// "Linux container". Nil for anything this file doesn't speak for, so callers fall back
    /// to the tool name unchanged.
    public static func label(for toolName: String) -> String? {
        switch bareName(toolName) {
        // The wire name is Claude Code's, but the shell behind it is hydrashell.
        case "Bash":                                            "hash"
        case "BashOutput":                                      "hash output"
        case MCPApprovalServer.copyArtifactToolName:             "Copy artifact"
        case MCPApprovalServer.macVMExecToolName:               "macOS VM"
        case MCPApprovalServer.macVMControlToolName:            "macOS VM"
        case MCPApprovalServer.macVMComputerToolName,
             MCPApprovalServer.macVMComputerBatchToolName:      "macOS VM screen"
        case MCPApprovalServer.macVMClearNotificationsToolName: "macOS VM notifications"
        case MCPApprovalServer.macVMOperatorToolName:           "macOS VM handoff"
        case MCPApprovalServer.linuxVMExecToolName:             "Linux VM"
        case MCPApprovalServer.linuxVMControlToolName:          "Linux VM"
        case MCPApprovalServer.linuxVMComputerToolName,
             MCPApprovalServer.linuxVMComputerBatchToolName:    "Linux VM screen"
        case MCPApprovalServer.linuxContainerToolName:          "Linux container"
        case MCPApprovalServer.orchestraWorkerToolName,
             MCPApprovalServer.legacyOrchestraWorkerToolName:   "Subagent"
        case MCPApprovalServer.orchestraPlanToolName:           "Delegation plan"
        case MCPApprovalServer.orchestraSuperviseToolName:      "Supervising subagents"
        case MCPApprovalServer.orchestraReplyToWorkerToolName:  "Reply to subagent"
        case MCPApprovalServer.orchestraArchiveSubsessionToolName: "Archive subagent"
        case MCPApprovalServer.orchestraUpdateWorkerToolName:  "Update subagent"
        case MCPApprovalServer.orchestraLedgerToolName:         "File ownership"
        case MCPApprovalServer.orchestraAskSupervisorToolName:  "Question for supervisor"
        case MCPApprovalServer.askUserToolName:                 "Question for you"
        case MCPApprovalServer.planReviewToolName:              "Plan review"
        case MCPApprovalServer.meshSendMessageToolName:         "Mesh message"
        case MCPApprovalServer.meshSubscribeTopicToolName:      "Mesh topic"
        case MCPApprovalServer.meshWaitForMessageToolName:      "Waiting for a mesh message"
        case MCPApprovalServer.monitorToolName:                 "Monitor"
        // "project knowledge" rather than "knowledge graph" — the graph is an implementation
        // detail, what the user cares about is that it's this project's.
        case MCPApprovalServer.knowledgeSearchToolName:         "Search project knowledge"
        case MCPApprovalServer.knowledgeGetToolName:            "Read project knowledge"
        case MCPApprovalServer.knowledgeAddToolName:            "Add project knowledge"
        case MCPApprovalServer.knowledgeEditToolName:           "Edit project knowledge"
        case MCPApprovalServer.obsidianStatusToolName:          "Obsidian status"
        case MCPApprovalServer.obsidianListToolName:            "List Obsidian"
        case MCPApprovalServer.obsidianReadToolName:            "Read Obsidian note"
        case MCPApprovalServer.obsidianSearchToolName:          "Search Obsidian"
        case MCPApprovalServer.obsidianGraphToolName:           "Obsidian graph"
        case MCPApprovalServer.obsidianWatchToolName:           "Obsidian watch"
        case MCPApprovalServer.obsidianWriteToolName:           "Write Obsidian note"
        case MCPApprovalServer.obsidianPatchToolName:           "Patch Obsidian note"
        case MCPApprovalServer.obsidianMoveToolName:            "Move Obsidian note"
        case MCPApprovalServer.obsidianDeleteToolName:          "Delete Obsidian note"
        case MCPApprovalServer.obsidianOpenToolName:            "Open Obsidian"
        case MCPApprovalServer.obsidianCommandToolName:         "Obsidian command"
        case MCPApprovalServer.obsidianPluginsToolName:         "Obsidian plugins"
        default:                                                 nil
        }
    }

    /// The tool name for an *approval* surface, where identity is what the user is deciding on:
    /// the pretty label when we have one, and otherwise the tool name with the `mcp__nucleic__`
    /// plumbing prefix dropped. Unlike ``label(for:)`` this never returns nil — every gated tool
    /// gets a name — and it never invents one, so a tool this file doesn't know still reads as
    /// its own identifier rather than as something friendlier than it is. Callers should keep
    /// the fully-qualified name reachable (a tooltip) so the exact tool is never in doubt.
    public static func gateLabel(for toolName: String) -> String {
        label(for: toolName) ?? bareName(toolName)
    }

    /// The present-progressive working-row line — "Running on a macOS VM…". Nil for tools this
    /// file doesn't speak for, so the caller keeps its own "Running <name>…" fallback.
    public static func gerund(for toolName: String) -> String? {
        switch bareName(toolName) {
        case MCPApprovalServer.copyArtifactToolName:             "Copying an artifact…"
        case MCPApprovalServer.macVMExecToolName:               "Running on a macOS VM…"
        case MCPApprovalServer.linuxVMExecToolName:             "Running on a Linux VM…"
        case MCPApprovalServer.linuxContainerToolName:          "Running in a Linux container…"
        case MCPApprovalServer.macVMComputerToolName,
             MCPApprovalServer.macVMComputerBatchToolName:      "Operating a macOS VM…"
        case MCPApprovalServer.linuxVMComputerToolName,
             MCPApprovalServer.linuxVMComputerBatchToolName:    "Operating a Linux VM…"
        case MCPApprovalServer.macVMClearNotificationsToolName: "Clearing VM notifications…"
        case MCPApprovalServer.macVMOperatorToolName:           "Waiting for you to drive the VM…"
        case MCPApprovalServer.macVMControlToolName:            "Managing the macOS VM…"
        case MCPApprovalServer.linuxVMControlToolName:          "Managing the Linux VM…"
        // The orchestra pair that *blocks* — spawning a worker and draining worker events — says
        // so, since "waiting" is the whole reason the session looks idle while it runs.
        case MCPApprovalServer.orchestraWorkerToolName,
             MCPApprovalServer.legacyOrchestraWorkerToolName:   "Delegating to a subagent…"
        case MCPApprovalServer.orchestraPlanToolName:           "Delegating a plan to subagents…"
        case MCPApprovalServer.orchestraSuperviseToolName:      "Waiting on subagents…"
        case MCPApprovalServer.orchestraReplyToWorkerToolName:  "Replying to a subagent…"
        case MCPApprovalServer.orchestraArchiveSubsessionToolName: "Archiving a subagent…"
        case MCPApprovalServer.orchestraUpdateWorkerToolName:  "Updating a subagent…"
        case MCPApprovalServer.orchestraLedgerToolName:         "Checking file ownership…"
        case MCPApprovalServer.orchestraAskSupervisorToolName:  "Asking the supervisor…"
        // Both of these park the session on a human, which is the one thing a "working" row that
        // said "Running…" would hide: nothing is going to move until someone answers.
        case MCPApprovalServer.askUserToolName:                 "Waiting on your answer…"
        case MCPApprovalServer.planReviewToolName:              "Waiting for plan review…"
        case MCPApprovalServer.meshWaitForMessageToolName:      "Waiting for a mesh message…"
        case MCPApprovalServer.meshSendMessageToolName:         "Sending a mesh message…"
        case MCPApprovalServer.meshSubscribeTopicToolName:      "Subscribing to a topic…"
        // Arming returns immediately — the watch itself runs outside the turn — so this is a
        // moment, not a wait.
        case MCPApprovalServer.monitorToolName:                 "Arming a monitor…"
        // All four are local reads and writes against the project's own store — none of them waits
        // on anything, so they read as momentary work rather than as a block.
        case MCPApprovalServer.knowledgeSearchToolName:         "Searching project knowledge…"
        case MCPApprovalServer.knowledgeGetToolName:            "Reading project knowledge…"
        case MCPApprovalServer.knowledgeAddToolName:            "Adding to project knowledge…"
        case MCPApprovalServer.knowledgeEditToolName:           "Editing project knowledge…"
        case MCPApprovalServer.obsidianStatusToolName:          "Checking Obsidian status…"
        case MCPApprovalServer.obsidianListToolName:            "Listing Obsidian items…"
        case MCPApprovalServer.obsidianReadToolName:            "Reading an Obsidian note…"
        case MCPApprovalServer.obsidianSearchToolName:          "Searching Obsidian…"
        case MCPApprovalServer.obsidianGraphToolName:           "Inspecting the Obsidian graph…"
        case MCPApprovalServer.obsidianWatchToolName:           "Updating an Obsidian watch…"
        case MCPApprovalServer.obsidianWriteToolName:           "Writing an Obsidian note…"
        case MCPApprovalServer.obsidianPatchToolName:           "Patching an Obsidian note…"
        case MCPApprovalServer.obsidianMoveToolName:            "Moving an Obsidian note…"
        case MCPApprovalServer.obsidianDeleteToolName:          "Deleting an Obsidian note…"
        case MCPApprovalServer.obsidianOpenToolName:            "Opening Obsidian…"
        case MCPApprovalServer.obsidianCommandToolName:         "Using an Obsidian command…"
        case MCPApprovalServer.obsidianPluginsToolName:         "Managing Obsidian plugins…"
        default:                                                 nil
        }
    }

    /// The past-tense verb + bucket key for a run of these calls in a tool-block headline —
    /// the sandbox arm of `ConversationIntelligence.familyKind`. Nil leaves the family alone.
    public static func family(for toolName: String) -> (key: String, verb: String)? {
        switch bareName(toolName) {
        case MCPApprovalServer.copyArtifactToolName:             ("copyartifact", "Copied an artifact")
        case MCPApprovalServer.macVMExecToolName:               ("macvmexec", "Ran on a macOS VM")
        case MCPApprovalServer.linuxVMExecToolName:             ("linuxvmexec", "Ran on a Linux VM")
        case MCPApprovalServer.linuxContainerToolName:          ("linuxcontainer", "Used a Linux container")
        case MCPApprovalServer.macVMComputerToolName,
             MCPApprovalServer.macVMComputerBatchToolName:      ("macvmcomputer", "Operated a macOS VM")
        case MCPApprovalServer.linuxVMComputerToolName,
             MCPApprovalServer.linuxVMComputerBatchToolName:    ("linuxvmcomputer", "Operated a Linux VM")
        case MCPApprovalServer.macVMClearNotificationsToolName: ("macvmnotifications", "Cleared VM notifications")
        case MCPApprovalServer.macVMOperatorToolName:           ("macvmoperator", "Asked you to drive the VM")
        case MCPApprovalServer.macVMControlToolName:            ("macvmcontrol", "Managed the macOS VM")
        case MCPApprovalServer.linuxVMControlToolName:          ("linuxvmcontrol", "Managed the Linux VM")
        // Shares `Task`/`Agent`'s bucket *and* its verb (see `ConversationIntelligence.familyKind`)
        // so a turn that delegates both ways still reads as one run. The verb stays the native
        // "subagent" one precisely because the group can be mixed — a managed-worker-only run is
        // titled from the worker cards themselves, not from this fallback.
        case MCPApprovalServer.orchestraWorkerToolName,
             MCPApprovalServer.legacyOrchestraWorkerToolName:
            ("task", HeuristicSummary.subagentVerb)
        case MCPApprovalServer.orchestraPlanToolName:           ("delegateplan", "Delegated a plan")
        case MCPApprovalServer.orchestraSuperviseToolName:      ("supervise", "Waited on subagents")
        case MCPApprovalServer.orchestraReplyToWorkerToolName:  ("replytoworker", "Replied to a subagent")
        case MCPApprovalServer.orchestraArchiveSubsessionToolName: ("archivesubsession", "Archived a subagent")
        case MCPApprovalServer.orchestraUpdateWorkerToolName:  ("updateworker", "Updated a subagent")
        case MCPApprovalServer.orchestraLedgerToolName:         ("scopeledger", "Checked file ownership")
        case MCPApprovalServer.orchestraAskSupervisorToolName:  ("asksupervisor", "Asked the supervisor")
        case MCPApprovalServer.askUserToolName:                 ("askuser", "Asked you")
        case MCPApprovalServer.planReviewToolName:              ("planreview", "Presented a plan")
        case MCPApprovalServer.meshSendMessageToolName:         ("meshsend", "Sent a mesh message")
        case MCPApprovalServer.meshSubscribeTopicToolName:      ("meshsubscribe", "Subscribed to a topic")
        case MCPApprovalServer.meshWaitForMessageToolName:      ("meshwait", "Waited for a mesh message")
        case MCPApprovalServer.monitorToolName:                 ("monitor", "Armed a monitor")
        // One bucket for all four, the way `Edit`/`MultiEdit`/`NotebookEdit` share "edit": a turn
        // that searches, reads and then writes back is one piece of work on one store, and reads as
        // one headline. A mixed run takes the first call's verb, which is the same trade the edit
        // family already makes.
        case MCPApprovalServer.knowledgeSearchToolName:         ("knowledge", "Searched project knowledge")
        case MCPApprovalServer.knowledgeGetToolName:            ("knowledge", "Read project knowledge")
        case MCPApprovalServer.knowledgeAddToolName:            ("knowledge", "Added project knowledge")
        case MCPApprovalServer.knowledgeEditToolName:           ("knowledge", "Edited project knowledge")
        case MCPApprovalServer.obsidianStatusToolName:          ("obsidian", "Checked Obsidian status")
        case MCPApprovalServer.obsidianListToolName:            ("obsidian", "Listed Obsidian items")
        case MCPApprovalServer.obsidianReadToolName:            ("obsidian", "Read an Obsidian note")
        case MCPApprovalServer.obsidianSearchToolName:          ("obsidian", "Searched Obsidian")
        case MCPApprovalServer.obsidianGraphToolName:           ("obsidian", "Inspected the Obsidian graph")
        case MCPApprovalServer.obsidianWatchToolName:           ("obsidian", "Updated an Obsidian watch")
        case MCPApprovalServer.obsidianWriteToolName:           ("obsidian", "Wrote an Obsidian note")
        case MCPApprovalServer.obsidianPatchToolName:           ("obsidian", "Patched an Obsidian note")
        case MCPApprovalServer.obsidianMoveToolName:            ("obsidian", "Moved an Obsidian note")
        case MCPApprovalServer.obsidianDeleteToolName:          ("obsidian", "Deleted an Obsidian note")
        case MCPApprovalServer.obsidianOpenToolName:            ("obsidian", "Opened Obsidian")
        case MCPApprovalServer.obsidianCommandToolName:         ("obsidian", "Used an Obsidian command")
        case MCPApprovalServer.obsidianPluginsToolName:         ("obsidian", "Managed Obsidian plugins")
        default:                                                 nil
        }
    }

    /// SF Symbol for the tool, so the glyph carries the same distinction the label does — a
    /// screen for computer-use, a box for a container, a power switch for a lifecycle op.
    public static func icon(for toolName: String) -> String? {
        switch bareName(toolName) {
        case MCPApprovalServer.copyArtifactToolName:             "doc.on.doc"
        case MCPApprovalServer.macVMExecToolName:               "macwindow"
        case MCPApprovalServer.linuxVMExecToolName:             "server.rack"
        case MCPApprovalServer.linuxContainerToolName:          "shippingbox"
        case MCPApprovalServer.macVMComputerToolName,
             MCPApprovalServer.macVMComputerBatchToolName,
             MCPApprovalServer.linuxVMComputerToolName,
             MCPApprovalServer.linuxVMComputerBatchToolName:    "cursorarrow.motionlines"
        case MCPApprovalServer.macVMClearNotificationsToolName: "bell.slash"
        case MCPApprovalServer.macVMOperatorToolName:           "hand.raised"
        case MCPApprovalServer.macVMControlToolName,
             MCPApprovalServer.linuxVMControlToolName:          "power"
        case MCPApprovalServer.orchestraWorkerToolName,
             MCPApprovalServer.legacyOrchestraWorkerToolName:   "person.2"
        case MCPApprovalServer.orchestraPlanToolName:           "person.3.sequence"
        case MCPApprovalServer.orchestraSuperviseToolName:      "eye"
        case MCPApprovalServer.orchestraReplyToWorkerToolName:  "arrowshape.turn.up.left"
        case MCPApprovalServer.orchestraArchiveSubsessionToolName: "archivebox"
        case MCPApprovalServer.orchestraUpdateWorkerToolName:  "slider.horizontal.3"
        case MCPApprovalServer.orchestraLedgerToolName:         "tablecells"
        case MCPApprovalServer.orchestraAskSupervisorToolName:  "questionmark.bubble"
        // Distinct from the supervisor's bubble: this one is pointed at a person.
        case MCPApprovalServer.askUserToolName:                 "person.crop.circle.badge.questionmark"
        case MCPApprovalServer.planReviewToolName:              "list.bullet.clipboard"
        case MCPApprovalServer.meshSendMessageToolName:         "paperplane"
        case MCPApprovalServer.meshSubscribeTopicToolName:      "dot.radiowaves.left.and.right"
        case MCPApprovalServer.meshWaitForMessageToolName:      "tray.and.arrow.down"
        case MCPApprovalServer.monitorToolName:                 "waveform.path.ecg"
        // The read pair carries the graph glyph — the connected nodes are the store itself — and the
        // write pair carries what it does to it, so a write never looks like a lookup.
        case MCPApprovalServer.knowledgeSearchToolName:         "magnifyingglass"
        case MCPApprovalServer.knowledgeGetToolName:            "point.3.connected.trianglepath.dotted"
        case MCPApprovalServer.knowledgeAddToolName:            "note.text.badge.plus"
        case MCPApprovalServer.knowledgeEditToolName:           "square.and.pencil"
        case MCPApprovalServer.obsidianStatusToolName:          "checkmark.circle"
        case MCPApprovalServer.obsidianListToolName:            "list.bullet"
        case MCPApprovalServer.obsidianReadToolName:            "note.text"
        case MCPApprovalServer.obsidianSearchToolName:          "magnifyingglass"
        case MCPApprovalServer.obsidianGraphToolName:           "point.3.connected.trianglepath.dotted"
        case MCPApprovalServer.obsidianWatchToolName:           "eye"
        case MCPApprovalServer.obsidianWriteToolName:           "square.and.pencil"
        case MCPApprovalServer.obsidianPatchToolName:           "pencil.and.outline"
        case MCPApprovalServer.obsidianMoveToolName:            "arrow.right"
        case MCPApprovalServer.obsidianDeleteToolName:          "trash"
        case MCPApprovalServer.obsidianOpenToolName:            "arrow.up.forward.app"
        case MCPApprovalServer.obsidianCommandToolName:         "terminal"
        case MCPApprovalServer.obsidianPluginsToolName:         "puzzlepiece.extension"
        default:                                                 nil
        }
    }

    // MARK: - Bodies

    /// The one-line rendering of a call's arguments, parsed per tool rather than dumped as
    /// JSON: a shell command reads as `$ swift build`, a computer-use action as
    /// `left click (120, 400)`, a container op as `exec — npm test`. Nil when the tool isn't
    /// one of ours or the input carries nothing worth showing (e.g. `mac_vm_clear_notifications`,
    /// which takes no arguments), in which case the caller falls back to its generic detail.
    public static func detail(for toolName: String, input: JSONValue) -> String? {
        func arg(_ key: String) -> String? {
            guard let value = input[key]?.stringValue else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        switch bareName(toolName) {
        case MCPApprovalServer.copyArtifactToolName:
            let source = arg("source").map(singleLine)
            let destination = arg("destination").map(singleLine)
            switch (source, destination) {
            case let (.some(source), .some(destination)): return "\(source) → \(destination)"
            case let (.some(source), .none): return source
            case let (.none, .some(destination)): return destination
            case (.none, .none): return nil
            }

        // The command itself, prompt-prefixed the way the host card renders it — a `$` reads as
        // "this is a shell line" without spending width on the word "command".
        case MCPApprovalServer.macVMExecToolName, MCPApprovalServer.linuxVMExecToolName:
            return arg("command").map { "$ \(singleLine($0))" }

        case MCPApprovalServer.macVMComputerToolName, MCPApprovalServer.linuxVMComputerToolName:
            return computerAction(input)

        case MCPApprovalServer.macVMComputerBatchToolName,
             MCPApprovalServer.linuxVMComputerBatchToolName:
            return batchSummary(input)

        case MCPApprovalServer.linuxContainerToolName:
            return containerOp(input)

        case MCPApprovalServer.macVMControlToolName, MCPApprovalServer.linuxVMControlToolName:
            return arg("op").map(controlOpPhrase)

        // The instructions are the whole point of the hand-off — they're what the user is being
        // asked to do — so they, not the reason, are the line.
        case MCPApprovalServer.macVMOperatorToolName:
            return arg("instructions").map(singleLine)

        // Takes no arguments: nothing to print beside the label.
        case MCPApprovalServer.macVMClearNotificationsToolName:
            return nil

        // The task label is what the worker was sent off to do — the prompt is the card's body,
        // not its headline.
        case MCPApprovalServer.orchestraWorkerToolName,
            MCPApprovalServer.legacyOrchestraWorkerToolName:
            return arg("task").map(singleLine)

        case MCPApprovalServer.orchestraPlanToolName:
            return planSummary(input)

        // Scoped to one batch or draining every worker; either way the count isn't known until
        // the call returns, so the scope is all there is to say up front.
        case MCPApprovalServer.orchestraSuperviseToolName:
            return arg("batch").map { "batch \(singleLine($0))" } ?? "all subagents"

        case MCPApprovalServer.orchestraReplyToWorkerToolName:
            return arg("reply").map(singleLine)

        case MCPApprovalServer.orchestraArchiveSubsessionToolName:
            return arg("worker_id").map(singleLine)

        // Lead with what actually changed — the granted paths, or the new batch — rather than the
        // worker id, which says nothing about the change.
        case MCPApprovalServer.orchestraUpdateWorkerToolName:
            let paths = (input["files"]?.arrayValue ?? []).compactMap {
                $0.stringValue ?? $0["path"]?.stringValue
            }
            let parts = [
                paths.isEmpty ? nil : paths.joined(separator: ", "),
                arg("batch").map { "→ batch \(singleLine($0))" },
            ].compactMap { $0 }
            return parts.isEmpty
                ? arg("worker_id").map(singleLine) : parts.joined(separator: " ")

        // The action is the whole story for a read; a change leads with the paths it touches.
        case MCPApprovalServer.orchestraLedgerToolName:
            let paths = (input["paths"]?.arrayValue ?? []).compactMap { $0.stringValue }
            let action = arg("action") ?? "list"
            return paths.isEmpty ? action : "\(action) \(paths.joined(separator: ", "))"

        case MCPApprovalServer.orchestraAskSupervisorToolName:
            return arg("question").map(singleLine)

        // What's actually being asked, rather than "1 item" for the `questions` array a generic
        // fallback would print.
        case MCPApprovalServer.askUserToolName:
            return questionSummary(input)

        case MCPApprovalServer.planReviewToolName:
            return arg("plan").map(singleLine)

        case MCPApprovalServer.meshSendMessageToolName:
            return messageSummary(input)

        case MCPApprovalServer.meshSubscribeTopicToolName:
            return arg("topic").map { "#\(singleLine($0))" }

        // A wait scoped to one topic is a different wait from a wait for anything addressed to this
        // session, and the row is the only place that distinction shows.
        case MCPApprovalServer.meshWaitForMessageToolName:
            return arg("topic").map { "#\(singleLine($0))" } ?? "any message"

        case MCPApprovalServer.monitorToolName:
            return monitorSummary(input)

        // The query is the whole call. An empty one isn't a degenerate search — it's the documented
        // way to ask for the overview — so it says so rather than going blank.
        case MCPApprovalServer.knowledgeSearchToolName:
            return arg("query").map(singleLine) ?? "overview"

        case MCPApprovalServer.knowledgeGetToolName:
            return entityNames(input)

        // Writes are shaped as arrays, so the row is what they add rather than the first element of
        // whichever array happened to be non-empty.
        case MCPApprovalServer.knowledgeAddToolName:
            return addSummary(input)

        case MCPApprovalServer.knowledgeEditToolName:
            return editSummary(input)

        case MCPApprovalServer.obsidianStatusToolName:
            return arg("vault_id").map(singleLine) ?? "all vaults"

        case MCPApprovalServer.obsidianListToolName:
            let kind = arg("kind") ?? "notes"
            return arg("path").map { "\(kind) — \(singleLine($0))" } ?? kind

        case MCPApprovalServer.obsidianReadToolName:
            return arg("path").map(singleLine)

        case MCPApprovalServer.obsidianSearchToolName:
            return arg("query").map(singleLine)

        case MCPApprovalServer.obsidianGraphToolName:
            let kind = arg("kind") ?? "graph"
            return arg("path").map { "\(kind) — \(singleLine($0))" } ?? kind

        case MCPApprovalServer.obsidianWatchToolName:
            let action = arg("action") ?? "subscribe"
            return arg("path_prefix").map { "\(action) — \(singleLine($0))" }
                ?? arg("subscription_id").map { "\(action) — \(singleLine($0))" }
                ?? action

        case MCPApprovalServer.obsidianWriteToolName:
            let mode = arg("mode") ?? "create"
            return arg("path").map { "\(mode) — \(singleLine($0))" } ?? mode

        case MCPApprovalServer.obsidianPatchToolName:
            return arg("path").map(singleLine)

        case MCPApprovalServer.obsidianMoveToolName:
            let from = arg("from").map(singleLine)
            let to = arg("to").map(singleLine)
            return [from, to].compactMap { $0 }.joined(separator: " → ")

        case MCPApprovalServer.obsidianDeleteToolName:
            let suffix = input["permanent"]?.boolValue == true ? " (permanent)" : " (trash)"
            return arg("path").map { singleLine($0) + suffix }

        case MCPApprovalServer.obsidianOpenToolName:
            return arg("path").map(singleLine) ?? "vault"

        case MCPApprovalServer.obsidianCommandToolName:
            let action = arg("action") ?? "list"
            return arg("id").map { "\(action) — \(singleLine($0))" } ?? action

        case MCPApprovalServer.obsidianPluginsToolName:
            let action = arg("action") ?? "list"
            return arg("id").map { "\(action) — \(singleLine($0))" } ?? action

        default:
            return nil
        }
    }

    /// The same parsed body as ``detail(for:input:)``, minus the `$` shell prompt — for a
    /// tool-block summary line, where the family's verb ("Ran on a macOS VM") already supplies
    /// the framing the prompt glyph would otherwise duplicate.
    public static func summaryItem(for toolName: String, input: JSONValue) -> String? {
        guard let detail = detail(for: toolName, input: input) else { return nil }
        return detail.hasPrefix("$ ") ? String(detail.dropFirst(2)) : detail
    }

    /// One computer-use step as prose — "left click (120, 400)", "type “hello”", "launch Xcode".
    /// Shared by the single-action tool and each step of the batch tool, which take the same
    /// fields. Falls back to the bare action verb when the step carries no useful argument, and
    /// to nil only when there's no action at all (a malformed call keeps the generic row).
    public static func computerAction(_ step: JSONValue) -> String? {
        func arg(_ key: String) -> String? {
            guard let value = step[key]?.stringValue else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let action = arg("action") else { return nil }
        let point: String? = {
            guard let x = step["x"]?.intValue, let y = step["y"]?.intValue else { return nil }
            return "(\(x), \(y))"
        }()
        let verb = actionVerb(action)
        switch action {
        case "screenshot", "cursor_position", "ax_dump":
            return verb
        case "left_click", "right_click", "double_click", "mouse_move", "left_click_drag",
             "ax_element_at":
            return [verb, point].compactMap { $0 }.joined(separator: " ")
        case "type":
            return arg("text").map { "\(verb) “\(clip(singleLine($0)))”" } ?? verb
        case "key":
            return arg("text").map { "\(verb) \(clip($0))" } ?? verb
        case "launch_app":
            return arg("text").map { "\(verb) \(clip($0))" } ?? verb
        // The starting page is the informative half of an `open_browser` with a `url` — "open chrome"
        // says far less than the address it lands on.
        case "open_browser":
            let target = arg("url") ?? arg("text")
            return target.map { "\(verb) \(clip($0))" } ?? verb
        case "scroll":
            let direction = arg("scroll_direction")
            let amount = step["scroll_amount"]?.intValue.map { String($0) }
            return ([verb, direction, amount].compactMap { $0 }).joined(separator: " ")
        case "wait":
            return step["duration_ms"]?.intValue.map { "\(verb) \($0)ms" } ?? verb
        // The AX verbs act on an element handle from the last dump, so the handle — and, for a
        // write, the value going into it — is the informative part.
        case "ax_press", "ax_focus":
            return arg("ref").map { "\(verb) \(clip($0))" } ?? verb
        case "ax_set_value":
            let ref = arg("ref")
            let value = arg("value").map { "“\(clip(singleLine($0)))”" }
            return ([verb, ref, value].compactMap { $0 }).joined(separator: " ")
        default:
            // An action we don't know yet still reads better de-underscored than raw.
            return ([verb, point].compactMap { $0 }).joined(separator: " ")
        }
    }

    /// "5 steps — left click, type, key…" for a batch call: the count (the thing that makes a
    /// batch a batch) plus the leading verbs, so the row says what the sequence does without
    /// unrolling every step's coordinates.
    private static func batchSummary(_ input: JSONValue) -> String? {
        guard let steps = input["steps"]?.arrayValue, !steps.isEmpty else { return nil }
        let count = "\(steps.count) step\(steps.count == 1 ? "" : "s")"
        var verbs: [String] = []
        for step in steps.prefix(3) {
            guard let action = step["action"]?.stringValue else { continue }
            verbs.append(actionVerb(action))
        }
        guard !verbs.isEmpty else { return count }
        let tail = steps.count > verbs.count ? "…" : ""
        return "\(count) — \(verbs.joined(separator: ", "))\(tail)"
    }

    /// A `linux_container` call as "op — argument": the lifecycle verb plus whichever field
    /// that op actually uses (the command for `exec`, the image or label for `create`, the
    /// container name for `stop`/`remove`). `list` takes nothing, so it stands alone.
    private static func containerOp(_ input: JSONValue) -> String? {
        func arg(_ key: String) -> String? {
            guard let value = input[key]?.stringValue else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let op = arg("op") else { return nil }
        let subject: String? = switch op {
        case "exec":   arg("command").map { "$ \(singleLine($0))" }
        case "create": arg("image") ?? arg("name")
        default:       arg("name")
        }
        guard let subject else { return op }
        return "\(op) — \(subject)"
    }

    /// A delegation plan as "7 tasks · 2 batches · 1 sequence", falling back to its prose when it
    /// carries no work groups. The shape distinguishes parallel fan-out from dependency chains.
    private static func planSummary(_ input: JSONValue) -> String? {
        let batches = input["batches"]?.arrayValue ?? []
        let sequences = input["sequences"]?.arrayValue ?? []
        let tasks = (batches + sequences).reduce(0) {
            $0 + ($1["tasks"]?.arrayValue?.count ?? 0)
        }
        guard tasks > 0 else {
            guard let plan = input["plan"]?.stringValue else { return nil }
            let trimmed = plan.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : singleLine(trimmed)
        }
        var parts = ["\(tasks) task\(tasks == 1 ? "" : "s")"]
        if batches.count > 1 || (!batches.isEmpty && !sequences.isEmpty) {
            parts.append("\(batches.count) batch\(batches.count == 1 ? "" : "es")")
        }
        if !sequences.isEmpty {
            parts.append("\(sequences.count) sequence\(sequences.count == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    /// An `nucleic_ask_user` call as the question itself — the thing the user is about to be asked,
    /// which is the whole content of the call. Several questions arrive as one prompt, so the first
    /// one leads and the rest are counted rather than concatenated into an unreadable run-on.
    private static func questionSummary(_ input: JSONValue) -> String? {
        let questions = input["questions"]?.arrayValue ?? []
        let texts = questions.compactMap {
            $0["question"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        .filter { !$0.isEmpty }
        guard let first = texts.first else { return nil }
        guard texts.count > 1 else { return singleLine(first) }
        return "\(singleLine(first)) (+\(texts.count - 1) more)"
    }

    /// A mesh send as "where — what": the destination (a `#topic` broadcast, or a host, or a
    /// specific session on one) and the opening of the body. Which of the two destinations was used
    /// is the first thing to know about the call, since broadcasting and addressing one session are
    /// different acts.
    private static func messageSummary(_ input: JSONValue) -> String? {
        func arg(_ key: String) -> String? {
            guard let value = input[key]?.stringValue else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let destination: String? = {
            if let topic = arg("topic") { return "#\(topic)" }
            guard let host = arg("to") else { return nil }
            return arg("session").map { "\(host)/\($0)" } ?? host
        }()
        let body = arg("body").map { clip(singleLine($0), limit: 60) }
        let parts = [destination, body].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " — ")
    }

    /// A monitor as what it's watching. The `description` is the label every delivered event carries,
    /// so it's the name the user will see again later; the source (the shell pipeline, or the socket)
    /// is the fallback when the call didn't bother with one.
    private static func monitorSummary(_ input: JSONValue) -> String? {
        func arg(_ key: String) -> String? {
            guard let value = input[key]?.stringValue else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let description = arg("description") { return singleLine(description) }
        if let command = arg("command") { return "$ \(singleLine(command))" }
        if let url = input["ws"]?["url"]?.stringValue, !url.isEmpty { return url }
        return nil
    }

    /// The entities a `nucleic_knowledge_get` asked for, joined — the names *are* the call. Accepts
    /// either the array or a lone `name`, since fetching one entity is the common case.
    private static func entityNames(_ input: JSONValue) -> String? {
        let names = (input["names"]?.arrayValue ?? [])
            .compactMap { ($0.stringValue ?? $0["name"]?.stringValue) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !names.isEmpty else {
            guard let name = input["name"]?.stringValue else { return nil }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return clip(names.joined(separator: ", "), limit: 60)
    }

    /// What a write puts into the graph — "2 entities, 3 relations" — counted per bucket, since the
    /// arrays are the payload and a single name plucked out of one of them would misrepresent the
    /// rest. Observations carried inside an entity count toward the observation total, so an add
    /// that nests them doesn't read as if it wrote none — and so do anchors, which the tool schema
    /// only ever nests, so counting the top-level bucket alone would report every anchor as zero.
    private static func addSummary(_ input: JSONValue) -> String? {
        let entities = input["entities"]?.arrayValue ?? []
        let nested = entities.reduce(0) { $0 + ($1["observations"]?.arrayValue?.count ?? 0) }
        let nestedAnchors = entities.reduce(0) { $0 + ($1["anchors"]?.arrayValue?.count ?? 0) }
        let buckets: [(singular: String, plural: String, count: Int)] = [
            ("entity", "entities", entities.count),
            ("observation", "observations",
             (input["observations"]?.arrayValue?.count ?? 0) + nested),
            ("relation", "relations", input["relations"]?.arrayValue?.count ?? 0),
            ("anchor", "anchors",
             (input["anchors"]?.arrayValue?.count ?? 0) + nestedAnchors),
        ]
        let parts = buckets.filter { $0.count > 0 }
            .map { "\($0.count) \($0.count == 1 ? $0.singular : $0.plural)" }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// An edit as how much it changes — "3 operations". The call carries several independent buckets
    /// (renames, observation updates, deletions), and which of them a mixed edit used says less in a
    /// one-line row than how many changes are about to land, so they're summed.
    private static func editSummary(_ input: JSONValue) -> String? {
        let operations = (input.objectValue ?? [:]).values
            .reduce(0) { $0 + ($1.arrayValue?.count ?? 0) }
        guard operations > 0 else { return nil }
        return "\(operations) operation\(operations == 1 ? "" : "s")"
    }

    /// A VM lifecycle op as a phrase rather than a bare verb, so "suspend" reads as an action
    /// taken on the VM and "status" doesn't look like a state label.
    private static func controlOpPhrase(_ op: String) -> String {
        switch op {
        case "status":  "check status"
        case "stop":    "power off"
        case "suspend": "suspend"
        case "resume":  "resume"
        case "restart": "restart"
        case "kill":    "delete and reset"
        default:        op
        }
    }

    /// `left_click` → "left click": computer-use action names are snake_case wire identifiers,
    /// and the underscores are the main thing that makes them look like plumbing. The `ax_`
    /// prefix expands to "accessibility" since the abbreviation means nothing to a reader.
    private static func actionVerb(_ action: String) -> String {
        switch action {
        case "ax_dump":       return "accessibility dump"
        case "ax_element_at": return "accessibility element at"
        case "ax_press":      return "press"
        case "ax_set_value":  return "set"
        case "ax_focus":      return "focus"
        default:              return action.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// Collapses a multi-line argument onto one line — a heredoc or a multi-line `type` payload
    /// would otherwise blow out a row sized for a single line.
    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ⏎ ")
    }

    /// Keeps an inline argument short enough that the label beside it stays readable. The row
    /// itself truncates too, but that would eat the whole line for a long payload.
    private static func clip(_ text: String, limit: Int = 40) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}

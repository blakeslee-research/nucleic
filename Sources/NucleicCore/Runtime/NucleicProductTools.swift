import Foundation
import HydrangeaCore

// Host-side registration of Nucleic's product tools (platform plan A2, slice P4): the Orchestra tools
// (`nucleic_worker`, `nucleic_delegate_plan`, `nucleic_supervise`, `nucleic_reply_to_worker`,
// `archive_subsession`, `nucleic_update_worker`, `nucleic_ask_supervisor`), mesh messaging, the four
// knowledge-graph tools, the thirteen Obsidian tools, `nucleic_pull_request_review`, the interaction
// tools `nucleic_ask_user` and `nucleic_review_plan`, and the user's bridged MCP servers.
//
// This used to be the product half of `ClaudeCodeBackend.registerNucleicTools`, and the Codex, Grok and
// ACP backends reached it by nesting a hidden Claude backend. The registration and the handlers moved
// here unchanged. What changed is who owns them: one `NucleicProductTools` per session holds what used
// to be fields of the Claude actor (the Obsidian watch subscriptions, and the approval round-trips'
// session, mode and event sink), and it registers on whichever approval server the caller hands it.
// `ClaudeCodeBackend.registerNucleicTools` delegates here today, and `NucleicToolEndpoint.lease`
// registers the same tools through the same type and advertises them in `ToolEndpointLease.tools`.
//
// This is the only code that reads the product keys of `RunExtensions`, so a plugin that consumes the
// lease reads none of them. The handlers reach the app through the run's own closures, the session's
// `ApprovalCoordinator`, and two closures: `emit` (transcript events, in order) and `cancelRun` (the user
// chose "cancel the run" on one of the approval cards). Neither names a backend.

// MARK: - Run values

/// What `registerNucleicTools` did with a run's bridged MCP servers.
///
/// A bridged server is only reachable because a registration put it on a virtual path of the
/// approval server. When that registration cannot happen, advertising the server anyway gives the
/// agent a tool surface where every call 404s, so every harness reads `skipped` and leaves those
/// servers out of its config and its pre-allow list.
struct MCPBridgedRegistration: Sendable {
    /// Servers now reachable under this run's token.
    var registered: [MCPBridgedServer] = []
    /// Servers the run asked for that could not be wired up.
    var skipped: [MCPBridgedServer] = []
    /// Why, in a fragment that reads inside a parenthetical.
    var reason: String?

    var skippedNames: Set<String> { Set(skipped.map(\.name)) }

    /// `spec` with the unreachable servers removed, so one expression covers "don't advertise it".
    func advertised(in spec: MCPLaunchSpec?) -> MCPLaunchSpec? {
        guard var spec, !skipped.isEmpty else { return spec }
        let unreachable = skippedNames
        spec.bridged.removeAll { unreachable.contains($0.name) }
        return spec
    }
}

/// Everything the product registration reads off a run, as one value, so the same registration serves a
/// backend's own `RunSpec` and a lease request. It reads the product keys through the same accessors
/// `RunSpec` offers, which is what keeps the registration code below identical to what it was on the
/// Claude actor.
struct NucleicProductToolRun: Sendable, NucleicRunExtensionReading {
    var sessionID: SessionID
    var worktree: WorktreePath
    var autoApprove: Bool
    var extensions: RunExtensions

    init(_ run: RunSpec) {
        self.sessionID = run.sessionID
        self.worktree = run.worktree
        self.autoApprove = run.autoApprove
        self.extensions = run.extensions
    }

    /// The run as a lease request describes it. The worktree and auto-approve flag come from
    /// ``PlatformToolRunScopeKey``.
    init(_ request: ToolEndpointRequest) {
        let scope = request.extensions[PlatformToolRunScopeKey.self]
        self.sessionID = request.sessionID
        self.worktree = scope?.worktree ?? ""
        self.autoApprove = scope?.autoApprove ?? false
        self.extensions = request.extensions
    }
}

// MARK: - Product tools

/// One session's host-side product tools. See the file header.
actor NucleicProductTools {
    private let approvals: ApprovalCoordinator
    private let now: @Sendable () -> Date
    private let streamEmit: @Sendable (AgentEvent.Kind, String?) -> Void
    private var cancelRunHandler: @Sendable () async -> Void
    /// Where events go when another provider's backend nests these tools (its own stream), instead of
    /// ``streamEmit``.
    private var eventSink: (@Sendable (AgentEvent.Kind, String?) -> Void)?
    private var sessionID: SessionID?
    /// Whether the current run is in auto-approve mode (set per run).
    private var autoApprove = false

    /// The session's Obsidian watch closure and the subscriptions successfully armed through it.
    /// These survive individual CLI turns and are reaped only when the backend session shuts down.
    private var obsidianWatchHandler:
        (@Sendable (ObsidianWatchRequest) async -> ObsidianWatchReply)?
    private var obsidianWatchSubscriptions: Set<String> = []

    init(
        approvals: ApprovalCoordinator,
        now: @escaping @Sendable () -> Date,
        emit: @escaping @Sendable (AgentEvent.Kind, String?) -> Void,
        cancelRun: @escaping @Sendable () async -> Void
    ) {
        self.approvals = approvals
        self.now = now
        self.streamEmit = emit
        self.cancelRunHandler = cancelRun
    }

    /// A nested runtime (Codex, Grok, ACP) serves these tools for an agent it runs itself: events go to
    /// its stream through `eventSink`.
    func configure(
        sessionID: SessionID, autoApprove: Bool,
        eventSink: (@Sendable (AgentEvent.Kind, String?) -> Void)?
    ) {
        self.sessionID = sessionID
        self.autoApprove = autoApprove
        self.eventSink = eventSink
    }

    /// A new lease on this session's tools supplies its own cancel callback (the per-turn plugin that
    /// holds the lease changes between turns; this actor and its Obsidian subscriptions do not).
    func bind(cancelRun: @escaping @Sendable () async -> Void) {
        cancelRunHandler = cancelRun
    }

    private func emit(_ kind: AgentEvent.Kind, nativeType: String?) {
        if let eventSink {
            eventSink(kind, nativeType)
            return
        }
        streamEmit(kind, nativeType)
    }

    /// The user chose "cancel the run" on one of these tools' approval cards.
    private func cancelRun() async { await cancelRunHandler() }

    // MARK: - Registration

    /// Register every agent-callable Nucleic tool whose semantics are provider-neutral and that is not a
    /// platform tool (see ``NucleicPlatformTools``).
    ///
    /// `bridgedApproval` lets a backend that nests this runtime own the bridged-tool gate: the
    /// default routes to this session's own handler, whose "cancel the run" is the bound `cancelRun`.
    /// Returns what actually happened to the run's bridged servers so the caller can avoid advertising a
    /// server that was never wired up.
    func register(
        on server: MCPApprovalServer,
        token: String,
        run: NucleicProductToolRun,
        bridge: (any MCPBridgeProviding)? = MCPBridgeLocator.current,
        bridgedApproval: MCPBridgedToolApprovalHandler? = nil
    ) async -> MCPBridgedRegistration {
        sessionID = run.sessionID
        autoApprove = run.autoApprove
        // Host MCP servers retain their real server identity by living at separate virtual paths on
        // this token-multiplexed HTTP server. The same RunSpec path is used by fresh runs and by
        // ResumeSpec after runSpec(forResume:) carries resume.mcp forward.
        var registration = MCPBridgedRegistration()
        let bridged = run.mcp?.bridged ?? []
        if !bridged.isEmpty {
            if let bridge, let sessionUUID = UUID(uuidString: run.sessionID.rawValue) {
                let scope = MCPBridgeScope(
                    // The run's own project, resolved with the spec — not "whichever bridged server
                    // happens to carry one". Only project-scoped imports set `config.projectID`, so
                    // a run whose servers are all global used to hand the bridge a nil project and
                    // share one stdio child process with every other project's session.
                    projectID: run.mcp?.projectID,
                    sessionID: sessionUUID,
                    worktree: run.worktree)
                let approval: MCPBridgedToolApprovalHandler = bridgedApproval ?? {
                    [weak self] call in
                    guard let self else { return .deny(reason: "Session terminated") }
                    return await self.handleBridgedToolApproval(call)
                }
                await server.registerBridgedServers(
                    token: token, servers: bridged, scope: scope, bridge: bridge,
                    approval: approval)
                registration.registered = bridged
            } else {
                // Both are real failure modes, not hypotheticals — no bridge is installed in a
                // process that never registered one, and a backend-assigned session id is not a
                // UUID. Either way the virtual paths do not exist, so the run must say so out loud
                // rather than advertise servers whose every call would 404 with the agent left to
                // guess why.
                registration.skipped = bridged
                registration.reason = bridge == nil
                    ? "Nucleic's MCP bridge is not running"
                    : "this session has no UUID identity"
                let names = bridged.map(\.name).sorted().joined(separator: ", ")
                emit(
                    .note(NoteEvent(
                        text: """
                            MCP server\(bridged.count == 1 ? "" : "s") unavailable this turn \
                            (\(registration.reason ?? "")): \(names). \
                            \(bridged.count == 1 ? "It was" : "They were") not advertised to the \
                            agent.
                            """,
                        icon: "exclamationmark.triangle")),
                    nativeType: nil)
            }
        }
        // Orchestra worker bridge: the fan-out tool creates Nucleic sessions instead of opaque
        // provider-native background tasks, so Nucleic enforces the configured worker model and
        // observes the worker lifecycle/transcript like any other chat.
        if run.orchestraActive, let spawner = run.orchestraWorkerSpawner {
            await server.registerOrchestraWorker(token: token) { call in
                let request = OrchestraWorkerRequest(
                    task: call.task, prompt: call.prompt, batch: call.batch, files: call.files,
                    intent: call.intent,
                    rebindWorkerID: call.rebindWorkerID.map(SessionID.init(rawValue:)),
                    readOnly: call.readOnly)
                return await spawner(request)
            }
        }
        // Plan delegation: `nucleic_delegate_plan` takes the supervisor's whole batched task list in one
        // call and spawns a worker per task. The supervisor's primary dispatch path; the single-spawn
        // tool above remains for one-off follow-up workers.
        if run.orchestraActive, let planHandler = run.orchestraPlanHandler {
            await server.registerOrchestraPlan(token: token) { call in
                let request = OrchestraPlanRequest(
                    plan: call.plan, batches: call.batches, sequences: call.sequences)
                return await planHandler(request)
            }
        }
        // Managed-worker bridge (non-Orchestra, Nucleic Control projects): the same
        // `nucleic_worker` tool in its BLOCKING shape — the call runs a worker session to
        // completion and returns its final reply inline, a drop-in for the native Task/Agent tool
        // (which is denied while this is active). Registered on the same handler slot as the
        // Orchestra spawner; the two are mutually exclusive per run, and the absence of a
        // `supervise` handler is what makes the tool advertise its blocking description.
        else if let blockingSpawner = run.blockingWorkerSpawner {
            await server.registerOrchestraWorker(token: token) { call in
                let request = OrchestraWorkerRequest(task: call.task, prompt: call.prompt)
                return await blockingSpawner(request)
            }
        }
        // Supervisor drive loop: `nucleic_supervise` (block for worker events) and
        // `nucleic_reply_to_worker` (answer a worker's question). Present for an active supervisor
        // alongside the spawner.
        if run.orchestraActive, let supervise = run.orchestraSuperviseHandler {
            await server.registerOrchestraSupervise(token: token) { batch in await supervise(batch) }
        }
        // Ask-the-user bridge: `nucleic_ask_user`, the provider-neutral counterpart to Claude Code's
        // built-in `AskUserQuestion`. Registered for every run EXCEPT a machine-spawned worker — a
        // worker has no user to reach and must route questions to its supervisor
        // (`nucleic_ask_supervisor`), whose handler's presence is this run's worker marker. Handled
        // here rather than app-side because the whole exchange is an approval round-trip this actor
        // already owns, which is what makes it work identically on Claude, Codex, and Grok.
        if run.orchestraAskSupervisorHandler == nil {
            await server.registerAskUser(token: token) { [weak self] call in
                guard let self else {
                    return .unavailable(message: "The session ended before the user could answer.")
                }
                return await self.handleAskUserCall(call)
            }
        }
        // The provider-neutral ExitPlanMode counterpart. Unlike ordinary questions, plan approval
        // is available to every agent, including managed workers, so they all reach the user through
        // one explicit Accept / Revise / Deny interface.
        await server.registerPlanReview(token: token) { [weak self] call in
            guard let self else {
                return .denied(
                    message: "The session ended before the plan could be reviewed; do not implement it.")
            }
            return await self.handlePlanReviewCall(call)
        }
        if run.orchestraActive, let replyToWorker = run.orchestraReplyToWorkerHandler {
            await server.registerOrchestraReplyToWorker(token: token) { call in
                let request = OrchestraReplyRequest(
                    workerID: SessionID(rawValue: call.workerID), reply: call.reply,
                    files: call.files, scopeMode: call.scopeMode)
                return await replyToWorker(request)
            }
        }
        if run.orchestraActive, let archiveSubsession = run.orchestraArchiveSubsessionHandler {
            await server.registerOrchestraArchiveSubsession(token: token) { workerID in
                await archiveSubsession(SessionID(rawValue: workerID))
            }
        }
        if run.orchestraActive, let updateWorker = run.orchestraUpdateWorkerHandler {
            await server.registerOrchestraUpdateWorker(token: token) { call in
                let request = OrchestraWorkerUpdateRequest(
                    workerID: SessionID(rawValue: call.workerID), files: call.files,
                    scopeMode: call.scopeMode, batch: call.batch,
                    batchPurpose: call.batchPurpose)
                return await updateWorker(request)
            }
        }
        // Write-scope ledger: `nucleic_scope_ledger`, the supervisor's structured, compaction-proof
        // record of which worker owns which files (LOCKING §11.8).
        if run.orchestraActive, let ledger = run.orchestraLedgerHandler {
            await server.registerOrchestraLedger(token: token) { call in
                guard let action = OrchestraLedgerAction(rawValue: call.action.lowercased()) else {
                    return .denied(
                        message: "Unknown action “\(call.action)”. Use list, check, release, or "
                            + "transfer.")
                }
                return await ledger(
                    OrchestraLedgerRequest(
                        action: action, workerID: call.workerID.map(SessionID.init(rawValue:)),
                        toWorkerID: call.toWorkerID.map(SessionID.init(rawValue:)),
                        paths: call.paths))
            }
        }
        // Worker-side bridge: `nucleic_ask_supervisor`. Present ONLY for a machine-spawned worker
        // (the app injects the handler iff this run is a worker), so it's the run's worker marker.
        if let askSupervisor = run.orchestraAskSupervisorHandler {
            await server.registerOrchestraAskSupervisor(token: token) { call in
                await askSupervisor(call.question)
            }
        }
        // Mesh messaging bridge: `nucleic_send_message` + `nucleic_subscribe_topic` (mesh
        // casting "messages" channel). Present only when the user enabled agent messaging in
        // Settings; the host stamps sender provenance, so tool args can't forge an identity.
        if let mesh = run.meshMessaging {
            await server.registerMeshMessaging(
                token: token,
                send: { request in await mesh.send(request) },
                subscribe: { topic in await mesh.subscribe(topic) },
                waitForMessage: { topic, timeout in await mesh.waitForMessage(topic, timeout) })
        }
        // Project knowledge-graph bridge: `nucleic_knowledge_search` / `_get` / `_add` / `_edit`.
        // One registration serves all four, so a session either has the project's graph or has none
        // of the tools. Present only when the app wired this run to a project-backed store.
        if let knowledge = run.knowledge {
            await server.registerKnowledge(token: token, handlers: knowledge)
        }
        // Obsidian vault bridge: all thirteen tools are one capability. The watch closure is wrapped
        // only to remember armed subscription ids, so session shutdown can unsubscribe deterministically;
        // approval for mutating calls remains on Claude's generic permission path.
        if let obsidian = run.obsidian {
            obsidianWatchHandler = obsidian.watch
            let watchDeliveryAvailable = run.obsidianEvents != nil
            let wrapped = ObsidianToolHandlers(
                status: obsidian.status,
                list: obsidian.list,
                read: obsidian.read,
                search: obsidian.search,
                graph: obsidian.graph,
                watch: { [weak self] request in
                    guard watchDeliveryAvailable else {
                        return .denied(
                            message: "Obsidian watch delivery is unavailable in this session.")
                    }
                    guard let self else { return .denied(message: "Session terminated.") }
                    return await self.handleObsidianWatch(request, using: obsidian.watch)
                },
                write: obsidian.write,
                patch: obsidian.patch,
                move: obsidian.move,
                delete: obsidian.delete,
                open: obsidian.open,
                command: obsidian.command,
                plugins: obsidian.plugins)
            await server.registerObsidian(token: token, handlers: wrapped)
        }
        // Structured pull-request review: `nucleic_pull_request_review`. Present only when the app
        // wired this run to a chat that was opened *for* a pull request, so the tool cannot exist
        // somewhere there is nothing to review.
        if let pullRequestReview = run.pullRequestReview {
            await server.registerPullRequestReview(
                token: token, handler: { review in await pullRequestReview.submit(review) })
        }
        return registration
    }

    // MARK: - Obsidian watches

    private func handleObsidianWatch(
        _ request: ObsidianWatchRequest,
        using handler: @escaping @Sendable (ObsidianWatchRequest) async -> ObsidianWatchReply
    ) async -> ObsidianWatchReply {
        let reply = await handler(request)
        guard case .result(let value) = reply else { return reply }
        switch request.action {
        case .subscribe:
            if let id = value["subscription_id"]?.stringValue {
                obsidianWatchSubscriptions.insert(id)
            }
        case .unsubscribe:
            if let id = request.subscriptionID { obsidianWatchSubscriptions.remove(id) }
        }
        return reply
    }

    /// Unsubscribe every Obsidian watch this session armed (session shutdown).
    func teardownObsidianWatches() async {
        let ids = obsidianWatchSubscriptions
        obsidianWatchSubscriptions.removeAll()
        guard let handler = obsidianWatchHandler else { return }
        obsidianWatchHandler = nil
        for id in ids {
            _ = await handler(ObsidianWatchRequest(action: .unsubscribe, subscriptionID: id))
        }
    }

    /// The Obsidian watch subscriptions currently armed, for tests.
    var armedObsidianWatches: Set<String> { obsidianWatchSubscriptions }

    // MARK: - Human-decision bridges

    /// Present an agent's Markdown plan through the shared approval coordinator and translate the
    /// ordinary Nucleic decision back into the plan tool's explicit three-way result.
    private func handlePlanReviewCall(
        _ call: MCPApprovalServer.PlanReviewCall
    ) async -> PlanReviewResult {
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: PlanReview.toolName,
            input: call.input,
            title: "Review plan",
            risk: .readOnly,
            createdAt: now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .allow, .allowAlways:
            return .approved
        case .deny(let reason):
            if let feedback = PlanReview.revisionFeedback(from: reason) {
                return .revise(feedback: feedback)
            }
            return .denied(
                message: reason ?? "The user denied the plan. Do not begin implementation.")
        case .cancelRun:
            await cancelRun()
            return .denied(message: "The user cancelled the run. Do not begin implementation.")
        }
    }

    /// Put the agent's multiple-choice questions in front of the human and block until they answer —
    /// Nucleic's provider-neutral `AskUserQuestion`.
    ///
    /// It deliberately raises an approval whose `toolName` is `AskUserQuestion`, because that is what
    /// every one of Nucleic's question surfaces keys on: the Mac `AskUserQuestionBar` wizard, the iOS
    /// card, the "Question(s) Asked" status, and the settled transcript card. So a Codex or Grok
    /// orchestrator's question renders exactly like Claude's built-in one, with no new UI.
    ///
    /// Unlike a permission gate this can never be auto-answered: the handler goes straight to
    /// `waitForDecision` without consulting the always-rule cache or auto-approve policy (which
    /// `NucleicApprovalPolicy.requiresExplicitUserDecision` excludes `AskUserQuestion` from anyway), so
    /// a question always reaches a person. The answers ride back in the decision's `updatedInput` — the
    /// same channel the Claude CLI expects — and are read out of it here.
    private func handleAskUserCall(_ call: MCPApprovalServer.AskUserCall) async -> AskUserResult {
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: AskUserQuestion.toolName,
            input: call.input,
            title: call.questions.first?.question ?? "The agent has a question",
            // Answering a question changes nothing on its own; the risk of the *work* is gated where
            // that work happens.
            risk: .readOnly,
            createdAt: now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .deny(let reason):
            return .declined(
                message: reason ?? "The user dismissed the question; proceed on your best judgment.")
        case .cancelRun:
            await cancelRun()
            return .declined(message: "The user cancelled the run.")
        case .allow(let updatedInput):
            guard let updatedInput else {
                return .declined(
                    message: "The user allowed the question without choosing an answer; proceed on "
                        + "your best judgment.")
            }
            let answers = Self.askUserAnswers(from: updatedInput, questions: call.questions)
            return answers.isEmpty
                ? .declined(
                    message: "The user answered without selecting an option; proceed on your best "
                        + "judgment.")
                : .answered(answers: answers)
        case .allowAlways:
            // No surface offers "always" for a question, but if one ever did there is nothing to read.
            return .declined(
                message: "No answer was recorded for the question; proceed on your best judgment.")
        }
    }

    /// Read the user's picks out of an answered `AskUserQuestion` payload, in the order the questions
    /// were asked. Mirrors `AskUserQuestion.updatedInput`: `answers` is keyed by the exact question
    /// text, with a string for a single-select and an array for a `multiSelect`. Questions the user
    /// left blank are omitted.
    static func askUserAnswers(
        from updatedInput: JSONValue, questions: [AskUserQuestion.Question]
    ) -> [(question: String, labels: [String])] {
        guard let answers = updatedInput["answers"] else { return [] }
        return questions.compactMap { question in
            guard let recorded = answers[question.question] else { return nil }
            let labels: [String]
            if let array = recorded.arrayValue {
                labels = array.compactMap { $0.stringValue }.filter { !$0.isEmpty }
            } else if let single = recorded.stringValue, !single.isEmpty {
                labels = [single]
            } else {
                labels = []
            }
            return labels.isEmpty ? nil : (question: question.question, labels: labels)
        }
    }

    // MARK: - Bridged MCP tool gate

    /// Gate a call to a user-configured host MCP server through Nucleic's shared approval surface,
    /// cancelling this session's run through the bound `cancelRun` when the user picks "cancel the run".
    func handleBridgedToolApproval(
        _ call: MCPBridgedToolCall
    ) async -> MCPBridgedToolDecision {
        await handleBridgedToolApproval(call) { [weak self] in
            await self?.cancelRun()
        }
    }

    /// Gate a call to a user-configured MCP server through Nucleic's shared approval surface.
    ///
    /// The one bridged-tool gate: every backend leases its tools, and a lease registers the
    /// single-argument shape above, whose "cancel the run" is the lease's `cancelRun` (the plugin
    /// stopping its own agent). This shape takes the cancel action explicitly, for a caller that passes
    /// `register` a `bridgedApproval` of its own.
    func handleBridgedToolApproval(
        _ call: MCPBridgedToolCall,
        onCancel: @Sendable () async -> Void
    ) async -> MCPBridgedToolDecision {
        let input = call.arguments ?? .object([:])
        let risk = MCPToolRisk.risk(for: call.annotations)

        // The external MCP boundary is not a filesystem path, so the project-misroute and lock
        // policies intentionally do not apply here. The upstream server owns the action after this
        // explicit tool-level gate.
        if call.approvalMode == .autoAllow {
            return MCPBridgedToolPolicy.preDecision(
                call: call, autoApprove: autoApprove, remembered: { _, _ in false }) ?? .allow
        }

        let hasRememberedRule: Bool
        if risk == .destructive {
            hasRememberedRule = false
        } else {
            hasRememberedRule = await approvals.cachedDecision(
                toolName: call.qualifiedName, input: input) != nil
        }
        if let decision = MCPBridgedToolPolicy.preDecision(
            call: call,
            autoApprove: autoApprove,
            remembered: { qualifiedName, arguments in
                qualifiedName == call.qualifiedName
                    && (arguments ?? .object([:])) == input
                    && hasRememberedRule
            })
        {
            return decision
        }

        let heading = "MCP \(call.serverName): \(call.toolName)"
        let summary = call.toolDescription?
            .split(whereSeparator: { $0.isNewline })
            .first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = summary.flatMap { $0.isEmpty ? nil : "\(heading)\n\($0)" } ?? heading
        let request = ApprovalRequest(
            id: .generate(),
            sessionID: sessionID ?? SessionID(rawValue: "unknown"),
            toolCallID: nil,
            toolName: call.qualifiedName,
            // Approval surfaces render JSONValue with prettyString(), keeping the exact upstream
            // arguments visible while preserving the same value for remembered-rule matching.
            input: input,
            title: title,
            risk: risk,
            createdAt: now())

        emit(.approvalRequested(request), nativeType: "mcp/tools/call")
        let resolved = await approvals.waitForDecision(request)
        emit(.approvalResolved(resolved), nativeType: nil)

        switch resolved.decision {
        case .allow:
            return .allow
        case .allowAlways:
            // The normal approval surfaces answer this button with `.toolName`, which the shared
            // coordinator records under call.qualifiedName. Destructive calls never offer the
            // button and the policy above never consults a remembered rule for them.
            return .allow
        case .deny(let reason):
            return .deny(reason: reason ?? "The user denied this MCP tool call.")
        case .cancelRun:
            await onCancel()
            return .deny(reason: "The user cancelled the run.")
        }
    }
}

// MARK: - Advertised tools

extension NucleicProductTools {
    /// The tools ``register(on:token:run:bridge:bridgedApproval:)`` registers for `run`, as the lease's
    /// `tools`. It states the registration's own conditions, in registration order, and
    /// `NucleicToolEndpointTests` pins that the list equals what the server serves.
    ///
    /// `nucleic_worker` supersedes the native subagent spawn, `nucleic_ask_user` the native question
    /// tool and `nucleic_review_plan` the native plan-exit tool. The ask and plan calls always surface
    /// an approval card. The bridged MCP servers are not tools of the Nucleic server: each lives at
    /// its own virtual path and is advertised through the lease's config document.
    static func advertisedTools(for run: NucleicProductToolRun) -> [AdvertisedTool] {
        typealias S = MCPApprovalServer
        var tools: [AdvertisedTool] = []
        func add(
            _ name: String, _ qualified: String, gated: Bool = false,
            replaces: [NativeToolRole] = []
        ) {
            // The spawner and blocking-spawner registrations share one handler slot.
            guard !tools.contains(where: { $0.name == name }) else { return }
            tools.append(
                AdvertisedTool(
                    name: name, qualifiedName: qualified, approvalGated: gated,
                    replacesNative: replaces))
        }
        // The conditions below are the registration's, in the same order, including the `else if`
        // that ties the blocking worker to the plan handler's `if`.
        if run.orchestraActive, run.orchestraWorkerSpawner != nil {
            add(
                S.orchestraWorkerToolName, S.qualifiedOrchestraWorkerToolName,
                replaces: [.subagentSpawn])
        }
        if run.orchestraActive, run.orchestraPlanHandler != nil {
            add(S.orchestraPlanToolName, S.qualifiedOrchestraPlanToolName)
        } else if run.blockingWorkerSpawner != nil {
            add(
                S.orchestraWorkerToolName, S.qualifiedOrchestraWorkerToolName,
                replaces: [.subagentSpawn])
        }
        if run.orchestraActive, run.orchestraSuperviseHandler != nil {
            add(S.orchestraSuperviseToolName, S.qualifiedOrchestraSuperviseToolName)
        }
        if run.orchestraAskSupervisorHandler == nil {
            add(S.askUserToolName, S.qualifiedAskUserToolName, gated: true, replaces: [.askUser])
        }
        add(S.planReviewToolName, S.qualifiedPlanReviewToolName, gated: true, replaces: [.planExit])
        if run.orchestraActive, run.orchestraReplyToWorkerHandler != nil {
            add(S.orchestraReplyToWorkerToolName, S.qualifiedOrchestraReplyToWorkerToolName)
        }
        if run.orchestraActive, run.orchestraArchiveSubsessionHandler != nil {
            add(S.orchestraArchiveSubsessionToolName, S.qualifiedOrchestraArchiveSubsessionToolName)
        }
        if run.orchestraActive, run.orchestraUpdateWorkerHandler != nil {
            add(S.orchestraUpdateWorkerToolName, S.qualifiedOrchestraUpdateWorkerToolName)
        }
        if run.orchestraActive, run.orchestraLedgerHandler != nil {
            add(S.orchestraLedgerToolName, S.qualifiedOrchestraLedgerToolName)
        }
        if run.orchestraAskSupervisorHandler != nil {
            add(S.orchestraAskSupervisorToolName, S.qualifiedOrchestraAskSupervisorToolName)
        }
        if run.meshMessaging != nil {
            add(S.meshSendMessageToolName, S.qualifiedMeshSendMessageToolName)
            add(S.meshSubscribeTopicToolName, S.qualifiedMeshSubscribeTopicToolName)
            add(S.meshWaitForMessageToolName, S.qualifiedMeshWaitForMessageToolName)
        }
        if run.knowledge != nil {
            add(S.knowledgeSearchToolName, S.qualifiedKnowledgeSearchToolName)
            add(S.knowledgeGetToolName, S.qualifiedKnowledgeGetToolName)
            add(S.knowledgeAddToolName, S.qualifiedKnowledgeAddToolName)
            add(S.knowledgeEditToolName, S.qualifiedKnowledgeEditToolName)
        }
        if run.obsidian != nil {
            add(S.obsidianStatusToolName, S.qualifiedObsidianStatusToolName)
            add(S.obsidianListToolName, S.qualifiedObsidianListToolName)
            add(S.obsidianReadToolName, S.qualifiedObsidianReadToolName)
            add(S.obsidianSearchToolName, S.qualifiedObsidianSearchToolName)
            add(S.obsidianGraphToolName, S.qualifiedObsidianGraphToolName)
            add(S.obsidianWatchToolName, S.qualifiedObsidianWatchToolName)
            add(S.obsidianWriteToolName, S.qualifiedObsidianWriteToolName)
            add(S.obsidianPatchToolName, S.qualifiedObsidianPatchToolName)
            add(S.obsidianMoveToolName, S.qualifiedObsidianMoveToolName)
            add(S.obsidianDeleteToolName, S.qualifiedObsidianDeleteToolName)
            add(S.obsidianOpenToolName, S.qualifiedObsidianOpenToolName)
            add(S.obsidianCommandToolName, S.qualifiedObsidianCommandToolName)
            add(S.obsidianPluginsToolName, S.qualifiedObsidianPluginsToolName)
        }
        if run.pullRequestReview != nil {
            add(S.pullRequestReviewToolName, S.qualifiedPullRequestReviewToolName)
        }
        return tools
    }
}

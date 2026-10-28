import Foundation
import SwiftUI
import NucleicCore

/// Immutable, off-main preparation for one transcript tool card. The canonical `ToolCall` and
/// `ToolResult` remain on `TranscriptItem` for replay/copy/export, but collapsed views consume this
/// bounded value instead of repeatedly walking recursive JSON in `body`.
struct ToolCardPresentation: Sendable {
    enum Kind: String, Sendable, Equatable {
        case generic
        case plan
        case gitCommit
        case answeredQuestion
        case hostExec
        case subagent
        case delegatedPlan
        case orchestraExchange
        case pullRequestReview
    }

    enum Lifecycle: Sendable, Equatable {
        case running
        case succeeded
        case failed
        case cancelled
    }

    struct QuestionAnswer: Sendable {
        let questions: [AskUserQuestion.Question]
        let answers: [String: [String]]
    }

    struct Host: Sendable {
        let command: String
        let summary: HostCommandSummary.Summary?
        let hasBreakdown: Bool
        let projectRoot: String?
        let worktreeRoot: String?
    }

    struct GitCommit: Sendable {
        let block: GitCommandSummary.Block
        let rawCommand: String
    }

    struct Subagent: Sendable {
        let type: String?
        let task: String
        let headline: String
        let failed: Bool
    }

    struct PlanWorker: Identifiable, Sendable {
        let sessionID: SessionID
        let task: String
        var id: String { sessionID.rawValue }
    }

    struct PlanBatch: Identifiable, Sendable {
        let name: String
        let purpose: String?
        let workers: [PlanWorker]
        let rejected: [String]
        var id: String { name }
    }

    struct DelegatedPlan: Sendable {
        let batches: [PlanBatch]?
        let denial: String?
        let planText: String?
    }

    /// A structured exchange on the supervisor/worker channel. These results are JSON envelopes
    /// for the model, but a transcript should read as a conversation: who asked, what they asked,
    /// and the reply that unblocked them.
    struct OrchestraExchange: Sendable {
        enum Kind: Sendable {
            case askedSupervisor(question: String, answer: String?, unavailable: Bool)
            /// `grantedScope` is the worker's full write scope after a reply that widened it
            /// (LOCKING §11.5) — empty for an ordinary answer. Shown because a scope change is
            /// otherwise invisible in the transcript, and it is the one thing in this exchange that
            /// alters what a worker is allowed to do to the user's files.
            case repliedToWorker(
                workerID: SessionID, question: Event?, answer: String,
                delivered: Bool, message: String?, grantedScope: [String])
            case supervised(events: [Event], remainingRunning: Int)
        }

        struct Event: Identifiable, Sendable {
            enum Kind: Sendable, Equatable { case question, completed, failed }

            let workerID: SessionID
            let task: String
            let kind: Kind
            /// The question, completion report, or failure explanation, depending on `kind`.
            let body: String
            var id: String { "\(workerID.rawValue)-\(kind)-\(body)" }
        }

        let kind: Kind
    }

    /// A structured review filed from a chat opened for a pull request. The findings are the card;
    /// the anchored ones are also sitting in the pull-request viewer as draft comments by the time
    /// this renders, which is what the card's footnote says.
    struct PullRequestReviewCardModel: Sendable {
        let review: PullRequestReview
    }

    struct Family: Sendable {
        let verb: String
        let fallbackLine: String
        let firstToolCallID: String?
        let signature: Int
        let isRead: Bool
        let isBash: Bool
        let callCount: Int

        func aiEligible(scope: ToolSummaryScope) -> Bool {
            if isRead { return false }
            if isBash { return true }
            return callCount > 1 && scope == .all
        }
    }

    let toolCallID: String
    /// O(1) invalidation token derived from the canonical input/result event sequences.
    let revision: UInt64
    let kind: Kind
    let icon: String
    let label: String
    let detail: String?
    let searchSummary: String?
    let family: Family?
    let renderWeight: Int
    let hasOutput: Bool
    let lifecycle: Lifecycle
    let payload: ToolPayloadReference?
    let plan: ExitPlanMode.Plan?
    let questionAnswer: QuestionAnswer?
    let host: Host?
    let gitCommit: GitCommit?
    let subagent: Subagent?
    let delegatedPlan: DelegatedPlan?
    let orchestraExchange: OrchestraExchange?
    let pullRequestReview: PullRequestReviewCardModel?
    /// Markdown that is visible while the card is collapsed (plan/commit bodies).
    let alwaysVisibleMarkdown: [String]
}

/// A lazy handle to a canonical result. Constructing the handle and checking `hasOutput` are O(1)
/// in payload size. Only a disclosure task calls `displayBody`, off the main actor, and receives an
/// already-capped string suitable for `Text`/`MarkdownText`.
struct ToolPayloadReference: Sendable {
    enum Mode: Sendable { case ordinary, workerReport }

    struct DisplayBody: Sendable {
        let text: String
        let elidedBytes: Int
        let isError: Bool
        let isCancelled: Bool
        let isMarkdown: Bool
    }

    let revision: UInt64
    let content: JSONValue
    let isError: Bool
    /// The tool that produced `content`, when the payload has a parse worth applying to it —
    /// currently MCP tool discovery, whose raw JSON is mostly `input_schema`. nil (and every
    /// other tool) renders the result text as it arrived.
    var tool: String? = nil

    nonisolated func displayBody(mode: Mode = .ordinary) -> DisplayBody? {
        // A discovery result renders as its parsed tool list rather than the JSON payload. Done
        // before `resultText`, so the schema blobs are never materialized into a display string.
        if tool == ToolSearchOutput.toolName, !isError,
            let parsed = ToolSearchOutput.parse(content)
        {
            let capped = TranscriptRow.cappedOutput(parsed.displayText)
            return DisplayBody(
                text: capped.text, elidedBytes: capped.elided, isError: false,
                isCancelled: false, isMarkdown: false)
        }
        var text = TranscriptRow.resultText(content)
        if mode == .workerReport, let envelope = Self.workerEnvelope(text) {
            if envelope.denied {
                text = envelope.message ?? ""
            } else if let ok = envelope.ok {
                text = ok ? (envelope.output ?? "") : (envelope.message ?? "")
            }
        }
        guard !text.isEmpty || isError else { return nil }
        let cancelled = TranscriptRow.canceledResultNote(text)
        let display = cancelled ?? text
        let capped = TranscriptRow.cappedOutput(display)
        return DisplayBody(
            text: capped.text,
            elidedBytes: capped.elided,
            isError: isError && cancelled == nil,
            isCancelled: cancelled != nil,
            // A worker/subagent report is agent prose, so it's Markdown whether or not it
            // happens to fence anything — bullets, `code` spans and links are the common case.
            // Ordinary tool output is raw text a Markdown pass would mangle (a diff's leading
            // `-`, a glob's `*`), so there it still takes a fence to opt in.
            isMarkdown: !isError && (mode == .workerReport || capped.text.contains("```")))
    }

    fileprivate struct WorkerEnvelope {
        let ok: Bool?
        let denied: Bool
        let output: String?
        let message: String?
    }

    fileprivate nonisolated static func workerEnvelope(_ text: String) -> WorkerEnvelope? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["ok"] != nil || object["denied"] != nil
        else { return nil }
        return WorkerEnvelope(
            ok: object["ok"] as? Bool,
            denied: object["denied"] as? Bool == true,
            output: object["output"] as? String,
            message: object["message"] as? String)
    }
}

/// Bounded headline preparation for one coalesced tool run.
struct ToolGroupPresentation: Sendable {
    enum Kind: Sendable, Equatable { case generic, orchestration, delegatedPlans }

    static let headlineLimit = 5

    let revision: UInt64
    let kind: Kind
    let callCount: Int
    let allFinished: Bool
    let completedCount: Int
    let failed: Bool
    let agentPurpose: String?
    let plainLines: [String]
    let plainLineCount: Int
    let families: [ToolCardPresentation.Family]
    let familyCount: Int
    let activeLockState: NoteLock.State?
}

/// The projection worker publishes one immutable lookup with its item array. Values compare by
/// their small revisions at the row boundary; no SwiftUI equality path touches JSON or descendants.
struct TranscriptCardPresentations: Sendable {
    static let empty = Self(
        tools: [:], groups: [:], nodeRevisions: [:], coldToolIDs: [], coldGroupIDs: [])
    let tools: [String: ToolCardPresentation]
    let groups: [String: ToolGroupPresentation]
    let nodeRevisions: [String: UInt64]
    /// Presentation models built (rather than memoization hits) in this projection revision.
    /// The render-cost pass uses these sets as a deterministic cold/warm construction signal.
    let coldToolIDs: Set<String>
    let coldGroupIDs: Set<String>

    func revision(for item: TranscriptItem) -> UInt64 {
        nodeRevisions[item.id] ?? 0
    }
}

private struct TranscriptCardPresentationsKey: EnvironmentKey {
    static let defaultValue = TranscriptCardPresentations.empty
}

extension EnvironmentValues {
    var transcriptCardPresentations: TranscriptCardPresentations {
        get { self[TranscriptCardPresentationsKey.self] }
        set { self[TranscriptCardPresentationsKey.self] = newValue }
    }
}

/// Mutable memoization owned exclusively by `TranscriptProjectionWorker`. The cache key is the
/// tool-call id plus canonical input/result sequence revisions; settled cards are returned without
/// re-parsing even while the live transcript tail keeps projecting.
struct TranscriptCardPresentationBuilder {
    private struct EventRevision: Hashable {
        var input: UInt64 = 0
        var result: UInt64 = 0
    }

    private struct CallKey: Hashable {
        let id: String
        let inputRevision: UInt64
        let resultRevision: UInt64
        let inputFingerprint: UInt64
        let resultFingerprint: UInt64
        let finished: Bool
        let hasResult: Bool
        let resultIsError: Bool
        let orchestraQuestionFingerprint: UInt64
        let worktreeRoot: String?
        let projectRoot: String?
    }

    private struct GroupKey: Hashable {
        let id: String
        let signature: Int
        let callCount: Int
        let revision: UInt64
        let worktreeRoot: String?
    }

    private var callCache: [CallKey: ToolCardPresentation] = [:]
    private var groupCache: [GroupKey: ToolGroupPresentation] = [:]

    mutating func update(
        items: [TranscriptItem],
        events: [AgentEvent],
        worktreeRoot: String?,
        projectRoot: String?,
        lockLines: [String: [NoteLock]],
        orchestraSeed: OrchestraPairing = .empty
    ) -> TranscriptCardPresentations {
        let revisions = Self.eventRevisions(events)
        let orchestraReplyQuestions = Self.orchestraReplyQuestions(events, seed: orchestraSeed)
        var tools: [String: ToolCardPresentation] = [:]
        var groups: [String: ToolGroupPresentation] = [:]
        var nodeRevisions: [String: UInt64] = [:]
        var liveCallKeys = Set<CallKey>()
        var liveGroupKeys = Set<GroupKey>()
        var coldToolIDs = Set<String>()
        var coldGroupIDs = Set<String>()

        func fallbackRevision(_ value: some Hashable) -> UInt64 {
            var hasher = Hasher()
            hasher.combine(value)
            return UInt64(bitPattern: Int64(hasher.finalize()))
        }

        func revision(for call: ToolCall, result: ToolResult?, finished: Bool) -> EventRevision {
            var revision = revisions[call.toolCallID] ?? EventRevision()
            // Hand-built/test projections may not have their canonical events alongside them.
            if revision.input == 0 { revision.input = fallbackRevision(call.input) }
            if result != nil, revision.result == 0 {
                revision.result = fallbackRevision(result!.content)
            }
            if finished { revision.input = max(revision.input, 1) }
            return revision
        }

        func combinedRevision(
            _ revision: EventRevision,
            inputFingerprint: UInt64,
            resultFingerprint: UInt64,
            finished: Bool,
            result: ToolResult?
        ) -> UInt64 {
            var hasher = Hasher()
            hasher.combine(revision.input)
            hasher.combine(revision.result)
            hasher.combine(inputFingerprint)
            hasher.combine(resultFingerprint)
            hasher.combine(finished)
            hasher.combine(result != nil)
            hasher.combine(result?.isError == true)
            return UInt64(bitPattern: Int64(hasher.finalize()))
        }

        func makeTool(
            call: ToolCall, result: ToolResult?, finished: Bool
        ) -> ToolCardPresentation {
            let eventRevision = revision(for: call, result: result, finished: finished)
            let inputFingerprint = Self.boundedFingerprint(call.input)
            let resultFingerprint = result.map { Self.boundedFingerprint($0.content) } ?? 0
            let orchestraQuestion = orchestraReplyQuestions[call.toolCallID]
            let orchestraQuestionFingerprint = Self.orchestraQuestionFingerprint(orchestraQuestion)
            let key = CallKey(
                id: call.toolCallID,
                inputRevision: eventRevision.input,
                resultRevision: eventRevision.result,
                inputFingerprint: inputFingerprint,
                resultFingerprint: resultFingerprint,
                finished: finished,
                hasResult: result != nil,
                resultIsError: result?.isError == true,
                orchestraQuestionFingerprint: orchestraQuestionFingerprint,
                worktreeRoot: worktreeRoot,
                projectRoot: projectRoot)
            liveCallKeys.insert(key)
            if let cached = callCache[key] { return cached }
            let value = Self.makeTool(
                call: call,
                result: result,
                finished: finished,
                revision: combinedRevision(
                    eventRevision,
                    inputFingerprint: inputFingerprint,
                    resultFingerprint: resultFingerprint,
                    finished: finished,
                    result: result),
                worktreeRoot: worktreeRoot,
                projectRoot: projectRoot,
                orchestraQuestion: orchestraQuestion)
            callCache[key] = value
            coldToolIDs.insert(call.toolCallID)
            return value
        }

        func combined(_ values: some Sequence<UInt64>) -> UInt64 {
            var hasher = Hasher()
            for value in values { hasher.combine(value) }
            return UInt64(bitPattern: Int64(hasher.finalize()))
        }

        @discardableResult
        func visit(_ items: [TranscriptItem]) -> UInt64 {
            var itemRevisions: [UInt64] = []
            itemRevisions.reserveCapacity(items.count)
            for item in items {
                switch item {
                case .tool(_, let call, let result, let finished, let children):
                    let presentation = makeTool(call: call, result: result, finished: finished)
                    tools[call.toolCallID] = presentation
                    let childRevision = visit(children)
                    let nodeRevision = combined([presentation.revision, childRevision])
                    nodeRevisions[item.id] = nodeRevision
                    itemRevisions.append(nodeRevision)
                case .toolGroup(let id, let signature, let entries):
                    var memberPresentations: [ToolCardPresentation] = []
                    memberPresentations.reserveCapacity(entries.count)
                    var groupRevision: UInt64 = 0
                    for entry in entries {
                        let presentation = makeTool(
                            call: entry.call, result: entry.result, finished: entry.finished)
                        tools[entry.call.toolCallID] = presentation
                        memberPresentations.append(presentation)
                        groupRevision = max(groupRevision, presentation.revision)
                        let childRevision = visit(entry.children)
                        groupRevision = combined([
                            groupRevision, presentation.revision, childRevision,
                        ])
                    }
                    var lockHasher = Hasher()
                    for entry in entries {
                        for lock in lockLines[entry.call.toolCallID] ?? [] {
                            lockHasher.combine(lock.state.rawValue)
                            lockHasher.combine(lock.paths)
                        }
                    }
                    groupRevision = combined([
                        groupRevision,
                        UInt64(bitPattern: Int64(lockHasher.finalize())),
                    ])
                    let key = GroupKey(
                        id: id,
                        signature: signature,
                        callCount: entries.count,
                        revision: groupRevision,
                        worktreeRoot: worktreeRoot)
                    liveGroupKeys.insert(key)
                    if let cached = groupCache[key] {
                        groups[id] = cached
                    } else {
                        let value = Self.makeGroup(
                            entries: entries,
                            presentations: memberPresentations,
                            revision: groupRevision,
                            worktreeRoot: worktreeRoot,
                            lockLines: lockLines)
                        groupCache[key] = value
                        groups[id] = value
                        coldGroupIDs.insert(id)
                    }
                    let nodeRevision = combined([
                        groups[id]?.revision ?? groupRevision, groupRevision,
                    ])
                    nodeRevisions[item.id] = nodeRevision
                    itemRevisions.append(nodeRevision)
                case .event(let event):
                    // An activity note's row keeps its seq while the projection rewrites it to
                    // past tense, so its text has to reach the revision or the row never redraws.
                    var nodeRevision = event.seq
                    if case .note(let note) = event.kind, note.activity != nil {
                        nodeRevision = fallbackRevision(
                            [String(event.seq), note.text, note.icon ?? ""])
                    }
                    nodeRevisions[item.id] = nodeRevision
                    itemRevisions.append(nodeRevision)
                case .assistant(let id, let text, let partial),
                     .thinking(let id, let text, let partial):
                    let nodeRevision = fallbackRevision([id, text, partial.description])
                    nodeRevisions[item.id] = nodeRevision
                    itemRevisions.append(nodeRevision)
                case .thinkingTokens(let id, let total, let delta, let elapsed):
                    let nodeRevision = fallbackRevision(
                        "\(id)|\(total)|\(delta)|\(elapsed)")
                    nodeRevisions[item.id] = nodeRevision
                    itemRevisions.append(nodeRevision)
                }
            }
            return combined(itemRevisions)
        }

        visit(items)
        callCache = callCache.filter { liveCallKeys.contains($0.key) }
        groupCache = groupCache.filter { liveGroupKeys.contains($0.key) }
        return TranscriptCardPresentations(
            tools: tools,
            groups: groups,
            nodeRevisions: nodeRevisions,
            coldToolIDs: coldToolIDs,
            coldGroupIDs: coldGroupIDs)
    }

    private static func eventRevisions(_ events: [AgentEvent]) -> [String: EventRevision] {
        var out: [String: EventRevision] = [:]
        out.reserveCapacity(events.count / 4)
        for event in events {
            switch event.kind {
            case .toolCallStarted(let call), .toolCallCompleted(let call):
                out[call.toolCallID, default: EventRevision()].input = event.seq
            case .toolResult(let result):
                out[result.toolCallID, default: EventRevision()].result = event.seq
            default:
                break
            }
        }
        return out
    }

    private static func makeTool(
        call: ToolCall,
        result: ToolResult?,
        finished: Bool,
        revision: UInt64,
        worktreeRoot: String?,
        projectRoot: String?,
        orchestraQuestion: ToolCardPresentation.OrchestraExchange.Event?
    ) -> ToolCardPresentation {
        let hasOutput = result.map { $0.isError || resultHasText($0.content) } ?? false
        let payload = hasOutput ? result.map {
            ToolPayloadReference(
                revision: revision, content: $0.content, isError: $0.isError, tool: call.name)
        } : nil
        let cancelled = result.flatMap { resultPrefix($0.content) }
            .flatMap(TranscriptRow.canceledResultNote) != nil
        let lifecycle: ToolCardPresentation.Lifecycle = if !finished {
            .running
        } else if cancelled {
            .cancelled
        } else if result?.isError == true {
            .failed
        } else {
            .succeeded
        }

        var kind: ToolCardPresentation.Kind = .generic
        var plan: ExitPlanMode.Plan?
        var questionAnswer: ToolCardPresentation.QuestionAnswer?
        var host: ToolCardPresentation.Host?
        var gitCommit: ToolCardPresentation.GitCommit?
        var subagent: ToolCardPresentation.Subagent?
        var delegatedPlan: ToolCardPresentation.DelegatedPlan?
        var orchestraExchange: ToolCardPresentation.OrchestraExchange?
        var pullRequestReview: ToolCardPresentation.PullRequestReviewCardModel?
        var markdown: [String] = []

        if AskUserQuestion.matches(toolName: call.name),
           let result, !result.isError,
           let questions = AskUserQuestion.questions(from: call.input) {
            let answers = AskUserQuestion.answers(
                in: TranscriptRow.resultText(result.content), for: questions)
            if !answers.isEmpty {
                kind = .answeredQuestion
                questionAnswer = .init(questions: questions, answers: answers)
            }
        }
        if kind == .generic, PlanReview.isPlanTool(call.name),
           let parsed = PlanReview.plan(from: call.input) {
            kind = .plan
            plan = parsed
            // A plan that states a Goal renders collapsed to it, so only the goal is Markdown the
            // mount has to typeset; the body stays cold until the card is expanded. A plan without
            // a Goal section renders in full, and so is measured and prewarmed in full.
            markdown = [parsed.goal ?? parsed.markdown]
        }
        if kind == .generic, PullRequestReview.isReviewTool(call.name),
           let parsed = PullRequestReview.review(from: call.input) {
            kind = .pullRequestReview
            pullRequestReview = .init(review: parsed)
            // The summary is what the card shows collapsed, so it's the only Markdown worth
            // typesetting up front; a finding's detail stays cold until its row is expanded.
            markdown = [parsed.summary]
        }
        if kind == .generic, call.name == "Bash",
           let command = call.input["command"]?.stringValue,
           let block = GitCommandSummary.block(for: command), block.isCommit {
            kind = .gitCommit
            gitCommit = .init(block: block, rawCommand: command)
            if let body = block.commit?.body, !body.isEmpty { markdown = [body] }
        }
        if kind == .generic,
           call.name == MCPApprovalServer.qualifiedHostExecToolName,
           let command = call.input["command"]?.stringValue, !command.isEmpty {
            kind = .hostExec
            let cwd = call.input["cwd"]?.stringValue ?? worktreeRoot
            let resolved = HostCommandSummary.expand(
                command,
                environment: HostCommandSummary.hostDisplayEnvironment(workingDirectory: cwd))
            let summary = HostCommandSummary.summary(for: resolved)
            host = .init(
                command: resolved,
                summary: summary,
                hasBreakdown: summary.map(hasHostBreakdown) ?? false,
                projectRoot: projectRoot,
                worktreeRoot: worktreeRoot)
        }
        if kind == .generic, isDelegatedPlan(call) {
            kind = .delegatedPlan
            delegatedPlan = parseDelegatedPlan(call: call, result: result)
        }
        if kind == .generic, let parsed = parseOrchestraExchange(
            call: call, result: result, replyQuestion: orchestraQuestion)
        {
            kind = .orchestraExchange
            orchestraExchange = parsed
        }
        if kind == .generic, TranscriptRow.isSubagentCall(call) {
            kind = .subagent
            let type = subagentType(call)
            let task = subagentTask(call)
            let failed = result.map { result in
                result.isError || (workerEnvelope(result.content).map {
                    $0.denied || $0.ok == false
                } ?? false)
            } ?? false
            subagent = .init(
                type: type,
                task: task,
                headline: type.map { "\($0) — \(task)" } ?? task,
                failed: failed)
        }

        let family = makeFamily(HeuristicSummary.families([call]).first, root: worktreeRoot)
        let searchSummary = call.name == "Grep"
            ? HeuristicSummary.toolGroupLines([call], relativeTo: worktreeRoot)
                .first.map(HeuristicSummary.terminated)
            : toolSearchSummary(call: call, result: result)
        return ToolCardPresentation(
            toolCallID: call.toolCallID,
            revision: revision,
            kind: kind,
            icon: TranscriptRow.toolIcon(call.name),
            label: TranscriptRow.toolLabel(call.name),
            detail: bounded(TranscriptRow.toolDetail(call, relativeTo: worktreeRoot)),
            searchSummary: bounded(searchSummary),
            family: family,
            renderWeight: renderWeight(kind: kind, hasOutput: hasOutput),
            hasOutput: hasOutput,
            lifecycle: lifecycle,
            payload: payload,
            plan: plan,
            questionAnswer: questionAnswer,
            host: host,
            gitCommit: gitCommit,
            subagent: subagent,
            delegatedPlan: delegatedPlan,
            orchestraExchange: orchestraExchange,
            pullRequestReview: pullRequestReview,
            alwaysVisibleMarkdown: markdown)
    }

    /// The collapsed headline for an MCP tool-discovery call, once its result lands: what was
    /// asked for and what came back ("Tools for “linear issue” · 3 tools · linear"). Until then
    /// (and for every other tool) nil, so the card keeps the ordinary "ToolSearch <query>" line.
    private static func toolSearchSummary(call: ToolCall, result: ToolResult?) -> String? {
        guard call.name == ToolSearchOutput.toolName, let result, !result.isError,
            let parsed = ToolSearchOutput.parse(result.content)
        else { return nil }
        guard let query = call.input["query"]?.stringValue, !query.isEmpty else {
            return parsed.summary
        }
        return "Tools for “\(query)” · \(parsed.summary)"
    }

    private static func makeGroup(
        entries: [ToolEntry],
        presentations: [ToolCardPresentation],
        revision: UInt64,
        worktreeRoot: String?,
        lockLines: [String: [NoteLock]]
    ) -> ToolGroupPresentation {
        let calls = entries.map(\.call)
        let kind: ToolGroupPresentation.Kind
        if calls.allSatisfy(isDelegatedPlan) {
            kind = .delegatedPlans
        } else if calls.allSatisfy(TranscriptRow.isSubagentCall) {
            kind = .orchestration
        } else {
            kind = .generic
        }
        let plain = HeuristicSummary.toolGroupLines(calls, relativeTo: worktreeRoot)
        let allFamilies = HeuristicSummary.families(calls).compactMap {
            makeFamily($0, root: worktreeRoot)
        }
        let purpose = calls.first.flatMap { call -> String? in
            guard call.name == "Task" || call.name == "Agent" else { return nil }
            let raw = call.input["description"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (raw?.isEmpty == false) ? bounded(raw) : nil
        }
        let activeLockState = entries.reversed().lazy.compactMap {
            lockLines[$0.call.toolCallID]?.last?.state
        }.first { $0 != .released }
        return ToolGroupPresentation(
            revision: revision,
            kind: kind,
            callCount: entries.count,
            allFinished: entries.allSatisfy(\.finished),
            completedCount: entries.lazy.filter { $0.result != nil }.count,
            failed: presentations.contains { $0.lifecycle == .failed },
            agentPurpose: purpose,
            plainLines: Array(plain.prefix(ToolGroupPresentation.headlineLimit)),
            plainLineCount: plain.count,
            families: Array(allFamilies.prefix(ToolGroupPresentation.headlineLimit)),
            familyCount: allFamilies.count,
            activeLockState: activeLockState)
    }

    private static func makeFamily(
        _ family: HeuristicSummary.ToolFamily?, root: String?
    ) -> ToolCardPresentation.Family? {
        guard let family else { return nil }
        return .init(
            verb: family.verb,
            fallbackLine: bounded(HeuristicSummary.line(for: family, relativeTo: root)) ?? family.verb,
            firstToolCallID: family.calls.first?.toolCallID,
            signature: TranscriptProjection.toolGroupSignature(family.calls),
            isRead: family.isRead,
            isBash: family.isBash,
            callCount: family.calls.count)
    }

    /// Constant-size payload-shape probe. A structured value always has a printable canonical
    /// representation; an array containing only one empty text part can produce a harmless empty
    /// disclosure after the async materializer rechecks it.
    private static func resultHasText(_ value: JSONValue) -> Bool {
        if let string = value.stringValue { return !string.isEmpty }
        return !value.isNull
    }

    /// Constant-depth payload fingerprint that distinguishes render-index skeletons from hydrated
    /// canonical values even though they retain the same event sequence. It samples bounded scalar
    /// prefixes and collection children; it never hashes a complete large body.
    private static func boundedFingerprint(_ value: JSONValue, depth: Int = 0) -> UInt64 {
        var hasher = Hasher()
        switch value {
        case .null:
            hasher.combine(0)
        case .bool(let bool):
            hasher.combine(1)
            hasher.combine(bool)
        case .number(let number):
            hasher.combine(2)
            hasher.combine(number)
        case .string(let string):
            hasher.combine(3)
            hasher.combine(string.utf8.count)
            hasher.combine(String(decoding: string.utf8.prefix(96), as: UTF8.self))
        case .array(let values):
            hasher.combine(4)
            hasher.combine(values.count)
            if depth < 2 {
                for child in values.prefix(2) {
                    hasher.combine(boundedFingerprint(child, depth: depth + 1))
                }
            }
        case .object(let values):
            hasher.combine(5)
            hasher.combine(values.count)
            if depth < 2 {
                for (key, child) in values.prefix(2) {
                    hasher.combine(key)
                    hasher.combine(boundedFingerprint(child, depth: depth + 1))
                }
            }
        }
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// Bounded prefix used only to recognize the CLI's short interruption boilerplate.
    private static func resultPrefix(_ value: JSONValue) -> String? {
        if let string = value.stringValue { return String(string.prefix(160)) }
        guard let first = value.arrayValue?.first?["text"]?.stringValue else { return nil }
        return String(first.prefix(160))
    }

    private static func workerEnvelope(_ value: JSONValue) -> ToolPayloadReference.WorkerEnvelope? {
        ToolPayloadReference.workerEnvelope(TranscriptRow.resultText(value))
    }

    private static func hasHostBreakdown(_ summary: HostCommandSummary.Summary) -> Bool {
        if summary.workingDirectory != nil || summary.invocations.count > 1 { return true }
        return summary.invocations.contains {
            $0.control != nil || !$0.flags.isEmpty || !$0.arguments.isEmpty || !$0.env.isEmpty
        }
    }

    private static func subagentType(_ call: ToolCall) -> String? {
        let raw = call.input["subagent_type"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.flatMap { $0.isEmpty ? nil : bounded($0) }
    }

    private static func subagentTask(_ call: ToolCall) -> String {
        for key in ["task", "description", "prompt"] {
            if let value = call.input[key]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return bounded(value) ?? "Subagent task"
            }
        }
        return "Subagent task"
    }

    private static func isDelegatedPlan(_ call: ToolCall) -> Bool {
        call.name == MCPApprovalServer.qualifiedOrchestraPlanToolName
    }

    /// Parse the MCP result once in the projection worker. This avoids giving SwiftUI a raw JSON
    /// result to repeatedly decode while a supervisor's transcript is streaming.
    private static func parseOrchestraExchange(
        call: ToolCall, result: ToolResult?,
        replyQuestion: ToolCardPresentation.OrchestraExchange.Event? = nil
    ) -> ToolCardPresentation.OrchestraExchange? {
        let name = SandboxToolDisplay.bareName(call.name)
        switch name {
        case MCPApprovalServer.orchestraAskSupervisorToolName:
            guard let question = nonEmpty(call.input["question"]?.stringValue) else { return nil }
            let envelope = result.flatMap(orchestraEnvelope)
            let answer = nonEmpty(envelope?["answer"]?.stringValue)
            let unavailable = envelope?["supervisor_unavailable"]?.boolValue == true
            return .init(kind: .askedSupervisor(
                question: question, answer: answer, unavailable: unavailable))

        case MCPApprovalServer.orchestraReplyToWorkerToolName:
            guard let worker = nonEmpty(call.input["worker_id"]?.stringValue),
                  let answer = nonEmpty(call.input["reply"]?.stringValue)
            else { return nil }
            let envelope = result.flatMap(orchestraEnvelope)
            let delivered = envelope?["ok"]?.boolValue ?? !(result?.isError ?? false)
            // Read the granted scope off the RESULT, not the call: the result is the scope the
            // worker actually ended up with (existing entries plus the grant), which is what the
            // user cares about, and it is absent when the grant was refused.
            let granted = (envelope?["scope"]?.arrayValue ?? []).compactMap {
                nonEmpty($0["path"]?.stringValue)
            }
            return .init(kind: .repliedToWorker(
                workerID: SessionID(rawValue: worker), question: replyQuestion, answer: answer,
                delivered: delivered,
                message: nonEmpty(envelope?["message"]?.stringValue),
                grantedScope: granted))

        case MCPApprovalServer.orchestraSuperviseToolName:
            guard let envelope = result.flatMap(orchestraEnvelope),
                  let rawEvents = envelope["events"]?.arrayValue
            else { return nil }
            let events = rawEvents.prefix(24).compactMap(parseOrchestraEvent)
            let remaining = envelope["remaining_running"]?.intValue ?? 0
            return .init(kind: .supervised(events: events, remainingRunning: remaining))

        default:
            return nil
        }
    }

    private static func orchestraEnvelope(_ result: ToolResult) -> JSONValue? {
        if let object = result.content.objectValue { return .object(object) }
        let text = TranscriptRow.resultText(result.content)
        return try? JSONValue(parsing: text)
    }

    private static func parseOrchestraEvent(
        _ raw: JSONValue
    ) -> ToolCardPresentation.OrchestraExchange.Event? {
        guard let worker = nonEmpty(raw["worker_id"]?.stringValue),
              let rawKind = raw["kind"]?.stringValue
        else { return nil }
        let kind: ToolCardPresentation.OrchestraExchange.Event.Kind
        let body: String?
        switch rawKind {
        case "question": kind = .question; body = raw["question"]?.stringValue
        case "completed": kind = .completed; body = raw["output"]?.stringValue
        case "failed": kind = .failed; body = raw["message"]?.stringValue
        default: return nil
        }
        guard let body = nonEmpty(body) else { return nil }
        return .init(
            workerID: SessionID(rawValue: worker),
            task: nonEmpty(raw["task"]?.stringValue) ?? "Subagent",
            kind: kind,
            body: body)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : bounded(trimmed, limit: 8_192)
    }

    /// The reply-question pairing's state at a seam: the question each worker was left waiting on
    /// by the supervise and reply events before it. A tool call's id never straddles a seam, so
    /// this is everything a fold of the events after the seam needs from the ones before it, and
    /// a caller that keeps it per seam parses each supervise result once instead of every pass.
    struct OrchestraPairing: Sendable {
        static let empty = Self()
        private(set) var pending: [SessionID: ToolCardPresentation.OrchestraExchange.Event] = [:]

        /// Folds in `events`, which follow what this state covers and end at a seam.
        mutating func absorb(_ events: some Sequence<AgentEvent>) {
            _ = fold(events, pairingReplies: false)
        }

        /// The question each reply call in `events` answers, keyed by the reply's tool-call id
        /// (only when `pairingReplies`), advancing `pending` past `events`.
        fileprivate mutating func fold(
            _ events: some Sequence<AgentEvent>, pairingReplies: Bool
        ) -> [String: ToolCardPresentation.OrchestraExchange.Event] {
            typealias Builder = TranscriptCardPresentationBuilder
            var calls: [String: ToolCall] = [:]
            var replies: [String: ToolCardPresentation.OrchestraExchange.Event] = [:]

            for event in events {
                switch event.kind {
                case .toolCallStarted(let call), .toolCallCompleted(let call):
                    calls[call.toolCallID] = call
                    guard pairingReplies,
                          SandboxToolDisplay.bareName(call.name)
                        == MCPApprovalServer.orchestraReplyToWorkerToolName,
                          let worker = Builder.nonEmpty(call.input["worker_id"]?.stringValue)
                    else { continue }
                    if let question = pending[SessionID(rawValue: worker)] {
                        replies[call.toolCallID] = question
                    }

                case .toolResult(let result):
                    guard let call = calls[result.toolCallID] else { continue }
                    if SandboxToolDisplay.bareName(call.name)
                        == MCPApprovalServer.orchestraSuperviseToolName,
                       case let .supervised(events, _) = Builder.parseOrchestraExchange(
                           call: call, result: result)?.kind
                    {
                        for question in events where question.kind == .question {
                            pending[question.workerID] = question
                        }
                    } else if SandboxToolDisplay.bareName(call.name)
                        == MCPApprovalServer.orchestraReplyToWorkerToolName,
                              let worker = Builder.nonEmpty(call.input["worker_id"]?.stringValue) {
                        pending[SessionID(rawValue: worker)] = nil
                    }

                default:
                    continue
                }
            }
            return replies
        }
    }

    /// Match an answer call to the outstanding question that made its worker wait. The source
    /// events are chronological, so a worker's second question replaces its first only after the
    /// first reply has already been recorded. `seed` is the pairing state before `events`.
    private static func orchestraReplyQuestions(
        _ events: [AgentEvent], seed: OrchestraPairing = .empty
    ) -> [String: ToolCardPresentation.OrchestraExchange.Event] {
        var pairing = seed
        return pairing.fold(events, pairingReplies: true)
    }

    private static func orchestraQuestionFingerprint(
        _ question: ToolCardPresentation.OrchestraExchange.Event?
    ) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(question?.workerID.rawValue)
        hasher.combine(question?.task)
        hasher.combine(question?.kind == .question)
        hasher.combine(question?.body)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    private static func parseDelegatedPlan(
        call: ToolCall, result: ToolResult?
    ) -> ToolCardPresentation.DelegatedPlan {
        let planRaw = call.input["plan"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let planText = planRaw.flatMap { $0.isEmpty ? nil : bounded($0, limit: 2_048) }
        guard let result,
              let text = Optional(TranscriptRow.resultText(result.content)),
              let data = text.data(using: .utf8),
              let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              envelope["ok"] != nil || envelope["denied"] != nil
        else { return .init(batches: nil, denial: nil, planText: planText) }
        if envelope["denied"] as? Bool == true {
            return .init(
                batches: nil,
                denial: bounded(envelope["message"] as? String) ?? "The plan was not dispatched.",
                planText: planText)
        }
        var purposes: [String: String] = [:]
        for batch in (call.input["batches"]?.arrayValue ?? [])
            + (call.input["sequences"]?.arrayValue ?? [])
        {
            guard let name = batch["name"]?.stringValue,
                  let purpose = batch["purpose"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !purpose.isEmpty
            else { continue }
            purposes[name] = bounded(purpose)
        }
        let batches = (envelope["batches"] as? [[String: Any]] ?? []).compactMap {
            raw -> ToolCardPresentation.PlanBatch? in
            guard let name = raw["batch"] as? String else { return nil }
            let workers = (raw["workers"] as? [[String: Any]] ?? []).compactMap {
                worker -> ToolCardPresentation.PlanWorker? in
                guard let id = worker["worker_id"] as? String, !id.isEmpty else { return nil }
                return .init(
                    sessionID: SessionID(rawValue: id),
                    task: bounded(worker["task"] as? String) ?? "Delegated task")
            }
            let rejected = (raw["rejected"] as? [[String: Any]] ?? []).compactMap {
                bounded($0["task"] as? String)
            }
            guard !workers.isEmpty || !rejected.isEmpty else { return nil }
            return .init(
                name: bounded(name) ?? name,
                purpose: purposes[name],
                workers: workers,
                rejected: rejected)
        }
        return .init(batches: batches.isEmpty ? nil : batches, denial: nil, planText: planText)
    }

    private static func renderWeight(kind: ToolCardPresentation.Kind, hasOutput: Bool) -> Int {
        let base: Int = switch kind {
        case .generic: 1
        case .hostExec, .gitCommit, .answeredQuestion, .plan: 3
        case .orchestraExchange, .pullRequestReview: 4
        case .subagent, .delegatedPlan: 5
        }
        return base + (hasOutput ? 1 : 0)
    }

    private static func bounded(_ value: String?, limit: Int = 512) -> String? {
        guard let value else { return nil }
        if value.count <= limit { return value }
        return String(value.prefix(limit)) + "…"
    }
}

/// Reusable async disclosure body. The task performs join/encode/JSON parsing and the display cap
/// away from the main actor; this view only receives bounded presentation text.
struct AsyncToolOutput: View {
    @Environment(\.appPalette) private var palette
    let payload: ToolPayloadReference
    var mode: ToolPayloadReference.Mode = .ordinary
    var markdown = true
    @State private var displayBody: ToolPayloadReference.DisplayBody?
    @State private var loaded = false

    var bodyView: some View {
        Group {
            if let body = displayBody {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: body.isCancelled
                        ? "stop.circle"
                        : body.isError ? "exclamationmark.triangle.fill" : "arrow.turn.down.right")
                        .font(.caption2)
                        .foregroundStyle(body.isError
                            ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.tertiary))
                        .frame(width: 15)
                    VStack(alignment: .leading, spacing: 6) {
                        if markdown, body.isMarkdown {
                            MarkdownText(markdown: body.text, bodySize: 12)
                        } else {
                            Text(body.text)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(body.isError
                                    ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                                .textSelection(.enabled)
                        }
                        if body.elidedBytes > 0 { TruncatedOutputNote(elided: body.elidedBytes) }
                    }
                    Spacer(minLength: 0)
                }
            } else if !loaded {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Preparing output…").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("No output")
                    .font(.caption).italic().foregroundStyle(.tertiary)
            }
        }
        .task(id: payload.revision) {
            displayBody = await Task.detached(priority: .userInitiated) {
                payload.displayBody(mode: mode)
            }.value
            loaded = true
        }
    }

    var body: some View { bodyView }
}

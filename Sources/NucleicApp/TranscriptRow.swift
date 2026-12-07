import SwiftUI
import AppKit
import UniformTypeIdentifiers
import NucleicProjection
import NucleicCore

/// Transcript display preferences.
enum TranscriptDisplay {
    /// When `false` (default), debug-level rows are hidden for a clean transcript;
    /// when `true`, advanced diagnostic detail is shown inline.
    static let showDebugKey = "nucleic.showDebugLines"
    /// When `true` (default), the merged tool-call lines are rephrased by the on-device
    /// model where eligible; when `false`, they stay the deterministic heuristic merge.
    /// (Consecutive calls coalesce into one block and merge by tool either way.)
    static let summarizeToolCallsKey = "nucleic.summarizeToolCalls"
    /// When `true` (default), file-lock lifecycle notes (waiting/acquired/released) show in
    /// the transcript; when `false`, they're hidden to keep the chat focused on the agent's work.
    static let showLockEventsKey = "nucleic.showLockEvents"
    /// When `true`, routed user messages show the inferred purpose, selected Intelligence
    /// level/model/effort, and routing rationale beneath the message bubble. Off by default:
    /// this is diagnostic provenance rather than part of the conversation.
    static let showPurposeDiagnosticsKey = "nucleic.showPurposeDiagnostics"

    /// Which tool-call families the AI rewrites when summarization is on (Bash only, or
    /// every non-Read family). Read is always a plain deterministic merge.
    static let toolSummaryScopeKey = "nucleic.toolSummaryScope"

    /// The persisted "summarize tool calls" preference, defaulting to `true` when
    /// unset (so the store mirrors `@AppStorage`'s default before Settings is opened).
    static var storedSummarizeToolCalls: Bool {
        UserDefaults.standard.object(forKey: summarizeToolCallsKey) as? Bool ?? true
    }

    /// The persisted tool-summary scope, defaulting to `.bashOnly` when unset (mirrors
    /// the `@AppStorage` default so the store agrees before Settings is opened). Bash-only
    /// is the safe default: the "all tool calls" scope drives the on-device model much
    /// harder and only suits strong chips (see `DeviceCapability`).
    static var storedToolSummaryScope: ToolSummaryScope {
        UserDefaults.standard.string(forKey: toolSummaryScopeKey)
            .flatMap(ToolSummaryScope.init(rawValue:)) ?? .bashOnly
    }
}

private struct TranscriptInSubagentKey: EnvironmentKey {
    static let defaultValue = false
}

private struct LockLinesKey: EnvironmentKey {
    static let defaultValue: [String: [NoteLock]] = [:]
}

extension EnvironmentValues {
    /// True while rendering rows *inside* a subagent's activity stream. Inner tool rows then
    /// show their literal "Read <path>" / "Bash <command>" lines rather than the AFM-rephrased
    /// summaries, which are only computed for the top-level conversation — so a nested Bash
    /// call reads straight away instead of stalling on a loading placeholder that never lands.
    var transcriptInSubagent: Bool {
        get { self[TranscriptInSubagentKey.self] }
        set { self[TranscriptInSubagentKey.self] = newValue }
    }

    /// File-lock lifecycle lines folded onto each tool card, keyed by tool-call id
    /// (`TranscriptProjection.items(_:worktreeRoot:)`). A card renders these as a 🔒 line so the
    /// lock reads as bracketing its edit rather than as a free-floating row after the call.
    var lockLinesByToolCall: [String: [NoteLock]] {
        get { self[LockLinesKey.self] }
        set { self[LockLinesKey.self] = newValue }
    }
}

/// The leading glyph and muted one-liner for a lock line folded onto a tool card.
enum LockLineStyle {
    static func icon(_ state: NoteLock.State) -> String {
        switch state {
        case .waiting: "hourglass"
        case .acquired: "lock.fill"
        case .released: "lock.open"
        }
    }

    /// One line per locked path, so locks taken together read as a list rather than a
    /// comma-joined, "+N more"-truncated run of filenames.
    static func lines(_ lock: NoteLock) -> [String] {
        let prefix: String
        switch lock.state {
        case .waiting: prefix = "Waiting for lock"
        case .acquired: prefix = "Locked"
        case .released: prefix = "Lock released"
        }
        guard !lock.paths.isEmpty else { return ["\(prefix) · no files"] }
        return lock.paths.map { "\(prefix) · \($0)" }
    }
}

/// The folded lock lines for one lock moment on a tool card: a small muted glyph + status per
/// path, matching the card's secondary detail styling. Hidden by the caller when the "Show lock
/// events" setting is off.
struct LockLineRow: View {
    let lock: NoteLock

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(LockLineStyle.lines(lock).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: LockLineStyle.icon(lock.state))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(width: 15)
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// The whole lock trail folded onto one tool card.
///
/// A short trail stays literal — an ordinary edit's waiting → acquired → released on one file
/// reads better in full than folded to its end state. A long one does not: a supervising turn
/// holds the lock for every file its workers touch, and one `Locked · <path>` row per event
/// turned that card into a hundred-line wall of the same eight words. Past `inlineLimit` the
/// trail collapses to a single summary line ("38 files held · 12 released") that expands into a
/// `LockDigest`: one entry per path at its latest state, written under its directory so a shared
/// prefix appears once instead of on every row.
struct LockLinesSection: View {
    let locks: [NoteLock]
    /// Trails at or below this many events render as plain lines (the common edit card).
    /// The Workers panel passes 0: its column is narrow and stacks every worker, so even a
    /// one-file trail reads better folded than as three near-identical lines.
    var inlineLimit: Int = Self.defaultInlineLimit
    /// Who holds these locks, for the disclosure's tooltip — "this call" on a tool card,
    /// "this worker" in the Workers panel.
    var subject: String = "this call"
    static let defaultInlineLimit = 4
    @State private var expanded = false

    var body: some View {
        if locks.count <= inlineLimit {
            VStack(alignment: .leading, spacing: 2) {
                // Locks taken in series collapse onto one line (paths truncated by `pathList`).
                ForEach(Array(LockDigest.mergingRuns(locks).enumerated()), id: \.offset) { _, lock in
                    LockLineRow(lock: lock)
                }
            }
        } else {
            let digest = LockDigest(locks)
            VStack(alignment: .leading, spacing: 5) {
                summary(digest)
                if expanded { LockDigestBody(digest: digest) }
            }
        }
    }

    private func summary(_ digest: LockDigest) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: LockLineStyle.icon(digest.dominantState))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(width: 15)
            Text(digest.headline)
                .font(.caption)
                .foregroundStyle(.secondary)
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        // Deliberately un-animated, like every other transcript disclosure — see `ToolCallRow`'s
        // tap handler for why a height animation isn't worth its cost here.
        .onTapGesture { expanded.toggle() }
        .help(expanded ? "Hide the files \(subject) locked" : "Show the files \(subject) locked")
    }
}

/// The expanded lock digest: a block per state, and within it one line per directory carrying
/// that directory's basenames. A directory holding a single file collapses back to its full path.
private struct LockDigestBody: View {
    let digest: LockDigest

    var body: some View {
        let sections = digest.sections
        VStack(alignment: .leading, spacing: 6) {
            ForEach(sections, id: \.state) { section in
                VStack(alignment: .leading, spacing: 3) {
                    // With one state the summary line above already names it; only a mixed
                    // trail needs each block labelled.
                    if sections.count > 1 { heading(section) }
                    ForEach(section.directories, id: \.directory) { directory in
                        group(directory)
                    }
                }
            }
        }
        .padding(.leading, 21)
    }

    private func heading(_ section: LockDigest.Section) -> some View {
        HStack(spacing: 5) {
            Image(systemName: LockLineStyle.icon(section.state))
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            Text("\(LockDigest.sectionTitle(section.state)) · \(section.count)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func group(_ directory: LockDigest.Directory) -> some View {
        if let path = directory.singlePath {
            Text(path)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text(directory.directory.isEmpty ? "./" : "\(directory.directory)/")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(directory.files.joined(separator: ", "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
            }
        }
    }
}

/// Constant-height substitute used by the transcript renderer A/B. It deliberately reads no tool
/// input, result, or child collection; the enclosing `ForEach` retains the production row identity.
private struct TranscriptBenchmarkCardSkeleton: View {
    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.secondary.opacity(0.16))
                .frame(width: 15, height: 15)
            RoundedRectangle(cornerRadius: 3)
                .fill(Color.secondary.opacity(0.13))
                .frame(width: 180, height: 11)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .background(Color.secondary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// The tail line under a capped output body (see `TranscriptRow.cappedOutput`): says how
/// much of a huge result was elided from *rendering*, so the cut is honest rather than a
/// silent truncation. The full text remains on the transcript item (and in the session log).
struct TruncatedOutputNote: View {
    /// UTF-8 bytes of output not rendered.
    let elided: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "ellipsis.circle")
                .font(.caption2)
            Text("Long output — showing the first \(TranscriptRow.outputDisplayCap.formatted()) characters (\(Int64(elided).formatted(.byteCount(style: .file))) more not rendered)")
                .font(.caption2)
        }
        .foregroundStyle(.tertiary)
    }
}

/// One transcript item rendered. Collapses tool calls/results to a compact line;
/// assistant text reads as prose; advanced-detail thinking shows muted/italic
/// (UX_MACOS "Session detail").
struct TranscriptRow: View, Equatable {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    @Environment(\.transcriptCardPresentations) private var cardPresentations
    let item: TranscriptItem
    /// Off-main invalidation token. Tool rows compare this instead of recursive payloads.
    var presentationRevision: UInt64 = 0
    /// Fixed for the life of a benchmark process. Production launches resolve to `.production`.
    var benchmarkVariant = TranscriptRenderBenchmarkConfiguration.current.variant
    /// Invoked with a user message's canonical `seq` when its "revert to here" arrow is
    /// tapped. `nil` hides the arrow (e.g. while a turn is running). Only user bubbles use it.
    var onRevert: ((UInt64) -> Void)? = nil
    /// Invoked when the "Log in" button on an authentication error is tapped. `nil` hides
    /// the button (falling back to a plain error line). Only the auth-error row uses it.
    var onLogin: (() -> Void)? = nil
    /// Invoked when the "Open VM Monitor" button on a "VM opened" note is tapped. `nil` hides
    /// the button (falling back to a plain note line). Only the VM-opened note uses it.
    var onOpenVMMonitor: (() -> Void)? = nil
    /// Invoked when the user taps **Skip** on a still-running skippable exec call — makes the agent
    /// give up on the (apparently stuck) call. `nil` hides the button (e.g. archived or peer-owned
    /// sessions). Only a running host/VM exec tool row surfaces it.
    var onSkip: ((ToolCall) -> Void)? = nil
    /// Invoked when the orchestration card's "view all workers" button is tapped — reveals the
    /// Workers panel, where a plan's whole fan-out is listed. `nil` hides the button (a surface
    /// with no panels around it, like the ephemeral chat window). Only the plan card uses it.
    var onOpenWorkers: (() -> Void)? = nil

    /// Row identity for SwiftUI's diff (via `.equatable()` at the transcript's ForEach).
    /// The closure properties make the default structural comparison always-false, so every
    /// streaming update re-rendered *every* row of the transcript. Their behavior depends
    /// only on presence (nil hides the control; the bodies are stable across renders), so
    /// compare that plus the item's content. Environment-driven updates (palette, the
    /// store's summary lines and lock lines) still invalidate a row independently.
    nonisolated static func == (lhs: TranscriptRow, rhs: TranscriptRow) -> Bool {
        // Equatable's `==` is nonisolated, but the compared properties are main-actor
        // isolated (the View is), so reading them here needs the isolation asserted.
        // SwiftUI runs `.equatable()` view diffing on the main actor, so this holds.
        MainActor.assumeIsolated {
            lhs.item.hasSameViewIdentityAndText(as: rhs.item)
                && lhs.presentationRevision == rhs.presentationRevision
                && lhs.benchmarkVariant == rhs.benchmarkVariant
                && (lhs.onRevert == nil) == (rhs.onRevert == nil)
                && (lhs.onLogin == nil) == (rhs.onLogin == nil)
                && (lhs.onOpenVMMonitor == nil) == (rhs.onOpenVMMonitor == nil)
                && (lhs.onSkip == nil) == (rhs.onSkip == nil)
                && (lhs.onOpenWorkers == nil) == (rhs.onOpenWorkers == nil)
        }
    }

    var body: some View {
        let _ = UIUpdateCounters.hit(.transcriptRowBody)
        switch benchmarkVariant {
        case .production:
            productionBody
        case .cardSkeletons:
            if isToolCard {
                TranscriptBenchmarkCardSkeleton().modifier(NonResponsePadding())
            } else {
                productionBody
            }
        case .genericCards:
            genericCardsBody
        case .textOnly:
            // `TranscriptProjectionWorker` filters non-text items after the shared projection but
            // before segmentation, so they leave neither empty native rows nor `VStack` spacing.
            productionBody
        }
    }

    @ViewBuilder
    private var productionBody: some View {
        switch item {
        case .assistant(_, let text, _):
            // Actual agent prose renders tight, with no extra padding — it's the
            // baseline the non-response rows are set apart from. Hovering reveals a
            // copy button that grabs the whole response verbatim.
            MarkdownText(markdown: text)
                .textSelection(.enabled)
                .copyable(text, help: "Copy response")
        case .thinking(_, let text, _):
            thinkingRow(text).modifier(NonResponsePadding())
        case .tool(_, let call, let result, let finished, let children):
            toolRow(
                call: call, result: result, finished: finished, children: children,
                presentation: cardPresentations.tools[call.toolCallID])
                .modifier(NonResponsePadding())
        case .toolGroup(let id, let signature, let calls):
            // A run made entirely of subagent spawns is a multi-agent fan-out — render it
            // as the gold orchestration card (parallel subagents with live status) rather
            // than the generic tool block.
            if cardPresentations.groups[id]?.kind == .delegatedPlans
                || (cardPresentations.groups[id] == nil
                    && calls.allSatisfy({ DelegatedPlan.isPlanCall($0.call) })) {
                // Each plan call is already a whole fan-out, so they stack as their own cards
                // rather than becoming rows of one (a plan carries batches, not a single task).
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(calls, id: \.call.toolCallID) { entry in
                        OrchestrationPlanCard(
                            call: entry.call, result: entry.result, finished: entry.finished,
                            presentation: cardPresentations.tools[entry.call.toolCallID]?.delegatedPlan,
                            onOpenWorkers: onOpenWorkers)
                    }
                }
                .modifier(NonResponsePadding())
            } else if cardPresentations.groups[id]?.kind == .orchestration
                || (cardPresentations.groups[id] == nil
                    && calls.allSatisfy({ Self.isSubagentCall($0.call) })) {
                OrchestrationCard(
                    calls: calls,
                    presentations: cardPresentations.tools,
                    presentation: cardPresentations.groups[id],
                    onOpenWorkers: onOpenWorkers)
                    .modifier(NonResponsePadding())
            } else {
                // The block supplies the single rounded container + padding; its inner
                // rows render chrome-less so they read as one contiguous card. A
                // non-subagent group never carries children, so they're dropped here.
                ToolGroupRow(
                    signature: signature,
                    calls: calls.map { (call: $0.call, result: $0.result, finished: $0.finished) },
                    presentation: cardPresentations.groups[id],
                    toolPresentations: cardPresentations.tools)
                    .modifier(NonResponsePadding())
            }
        case .thinkingTokens(_, let total, let delta, let elapsed):
            thinkingTokensRow(total: total, delta: delta, elapsed: elapsed)
                .modifier(NonResponsePadding())
        case .event(let event):
            rawEventBody(event).modifier(NonResponsePadding())
        }
    }

    @ViewBuilder
    private var genericCardsBody: some View {
        switch item {
        case .tool(_, let call, let result, let finished, _):
            ToolCallRow(
                call: call, result: result, finished: finished,
                presentation: cardPresentations.tools[call.toolCallID],
                worktreeRoot: store.openTranscriptWorktreeRoot)
                .modifier(NonResponsePadding())
        case .toolGroup(let id, let signature, let calls):
            ToolGroupRow(
                signature: signature,
                calls: calls.map {
                    (call: $0.call, result: $0.result, finished: $0.finished)
                }, presentation: cardPresentations.groups[id],
                toolPresentations: cardPresentations.tools)
                .modifier(NonResponsePadding())
        default:
            productionBody
        }
    }

    private var isToolCard: Bool {
        switch item {
        case .tool, .toolGroup:
            return true
        case .event(let event):
            if case .fileChange = event.kind { return true }
            return false
        case .assistant, .thinking, .thinkingTokens:
            return false
        }
    }

    nonisolated static func isTextOnlyBenchmarkItem(_ item: TranscriptItem) -> Bool {
        switch item {
        case .assistant:
            return true
        case .event(let event):
            switch event.kind {
            case .userText:
                return true
            case .assistantText(let chunk):
                return !chunk.isPartial
            default:
                return false
            }
        case .thinking, .tool, .toolGroup, .thinkingTokens:
            return false
        }
    }

    // MARK: - Tool row

    /// A completed `AskUserQuestion` renders as a pretty Q&A card (the question plus the
    /// option the user picked) rather than the opaque "AskUserQuestion {…}" tool card;
    /// every other tool — and an as-yet-unanswered question — stays the normal collapsible
    /// `ToolCallRow`.
    @ViewBuilder
    private func toolRow(
        call: ToolCall, result: ToolResult?, finished: Bool,
        children: [TranscriptItem], presentation: ToolCardPresentation?
    ) -> some View {
        // A Skip closure bound to this specific call, offered only while it's a running, skippable
        // host/VM exec call (and the host provided an `onSkip` — nil for archived / peer-owned chats).
        let skipThisCall: (() -> Void)? =
            (!finished && MCPApprovalServer.isSkippable(toolName: call.name))
            ? onSkip.map { skip in { skip(call) } }
            : nil
        if let value = presentation?.questionAnswer {
            AskUserQuestionResultCard(questions: value.questions, answers: value.answers)
        } else if presentation == nil,
                  let card = answeredQuestionCard(call: call, result: result) {
            card
        } else if let filed = presentation?.pullRequestReview {
            PullRequestReviewCard(review: filed.review)
        } else if let exchange = presentation?.orchestraExchange {
            OrchestraExchangeCard(exchange: exchange)
        } else if let plan = presentation?.plan {
            ExitPlanModeCard(plan: plan, collapsible: true)
        } else if presentation == nil, let card = planCard(call: call) {
            card
        } else if let git = presentation?.gitCommit {
            GitBlockCard(
                block: git.block, rawCommand: git.rawCommand,
                outputPayload: presentation?.payload)
        } else if presentation == nil,
                  let card = gitCommitCard(call: call, result: result) {
            card
        } else if let host = presentation?.host {
            HostExecToolCard(
                command: host.command,
                outputPayload: presentation?.payload,
                hasOutput: presentation?.hasOutput == true,
                parsed: host.summary,
                preparedHasBreakdown: host.hasBreakdown,
                finished: finished,
                isError: presentation?.lifecycle == .failed,
                onSkip: skipThisCall,
                projectRoot: host.projectRoot,
                worktreeRoot: host.worktreeRoot)
        } else if presentation == nil,
                  let card = hostExecCard(
                    call: call, result: result, finished: finished, onSkip: skipThisCall) {
            card
        } else if DelegatedPlan.isPlanCall(call) {
            // A delegation plan is a fan-out in a single call: it spawns a worker per task across
            // its batches, so it gets the same multi-agent card a Task wave does — built from the
            // plan's dispatch ack plus each worker session's live state.
            OrchestrationPlanCard(
                call: call, result: result, finished: finished,
                presentation: presentation?.delegatedPlan,
                onOpenWorkers: onOpenWorkers)
        } else if Self.isSubagentCall(call) {
            // A lone delegation renders as its own gold card (type, task, and
            // running/done/failed status), making delegated work read distinctly from the
            // agent's own tool calls. Its inner Read/Bash/Edit stream nests inside, on expand.
            SubagentCard(
                call: call, result: result, finished: finished, children: children,
                presentation: presentation?.subagent,
                payload: presentation?.payload)
        } else {
            ToolCallRow(call: call, result: result, finished: finished,
                        presentation: presentation,
                        worktreeRoot: store.openTranscriptWorktreeRoot,
                        onSkip: skipThisCall)
        }
    }

    /// Whether `call` delegates work — Claude Code's `Task` tool (and the `Agent` alias), or
    /// Nucleic's own `nucleic_worker` spawn. These all get the dedicated delegation /
    /// orchestration cards instead of a generic tool row. A `nucleic_worker` worker runs as its
    /// own observed session (surfaced in the Workers panel), so unlike a `Task` it carries no
    /// nested `children` here — its card shows the final output it returned instead.
    nonisolated static func isSubagentCall(_ call: ToolCall) -> Bool {
        call.name == "Task" || call.name == "Agent"
            || isManagedWorkerCall(call)
    }

    /// Whether `call` is specifically a *Nucleic-managed* worker spawn, as opposed to the
    /// provider's own in-transcript `Task`/`Agent` subagent. The two share cards but not their
    /// noun: only the managed one is a "Worker" with a session of its own. Matches the pre-rename
    /// wire name too, so worker cards in older transcripts keep reading as workers.
    nonisolated static func isManagedWorkerCall(_ call: ToolCall) -> Bool {
        MCPApprovalServer.isQualifiedOrchestraWorkerTool(call.name)
    }

    /// A git commit pipeline renders as the same structured card the approval shows — subject,
    /// body, and steps — rather than the raw "Bash <command>" row. The literal command stays
    /// reachable under the card's "Show command", and a trailing `git log` result (the new
    /// hash) shows beneath it. Nil for any non-commit Bash call, which keeps the normal row.
    private func gitCommitCard(call: ToolCall, result: ToolResult?) -> GitBlockCard? {
        guard call.name == "Bash",
              let command = call.input["command"]?.stringValue,
              let block = GitCommandSummary.block(for: command), block.isCommit
        else { return nil }
        let output = result.map { Self.resultText($0.content) }.flatMap { $0.isEmpty ? nil : $0 }
        return GitBlockCard(block: block, rawCommand: command, output: output)
    }

    /// A `mcp__nucleic__host_exec` call renders as a structured host-execution card — a
    /// host-machine glyph, the command pretty-printed with a `$` prompt, and its output revealed
    /// on tap — instead of the generic "mcp__nucleic__host_exec {"command": …}" JSON row the
    /// catch-all tool card would show. Nil for any other tool (which keeps the normal row), and
    /// for a host call with no command (a malformed input falls back to the generic row).
    private func hostExecCard(call: ToolCall, result: ToolResult?, finished: Bool,
                              onSkip: (() -> Void)?) -> HostExecToolCard? {
        guard call.name == MCPApprovalServer.qualifiedHostExecToolName,
              let command = call.input["command"]?.stringValue, !command.isEmpty
        else { return nil }
        // An interrupt-cancelled call shows the factual note, not the CLI's rejection boilerplate.
        let raw = result.map { Self.resultText($0.content) }.flatMap { $0.isEmpty ? nil : $0 }
        let canceled = raw.flatMap { Self.canceledResultNote($0) }
        let output = canceled ?? raw
        // Match the approval card: show what the command actually resolves to on the host — `$PWD`
        // and other substitutions expanded — rather than the literal `$PWD`. `PWD` resolves to the
        // exact directory the command ran in, which the backend records on the call as `cwd`; older
        // transcripts without it fall back to the session's working directory.
        let cwd = call.input["cwd"]?.stringValue ?? store.openTranscriptWorktreeRoot
        let resolved = HostCommandSummary.expand(
            command,
            environment: HostCommandSummary.hostDisplayEnvironment(workingDirectory: cwd))
        return HostExecToolCard(
            command: resolved, output: output, finished: finished,
            isError: result?.isError == true && canceled == nil,
            onSkip: onSkip,
            projectRoot: store.openSession.flatMap { store.project($0.projectID)?.rootPath },
            worktreeRoot: store.openTranscriptWorktreeRoot)
    }

    /// The pretty card for an `ExitPlanMode` call — the plan the agent presents on its way out
    /// of plan mode, rendered as formatted Markdown rather than the escaped-JSON blob the generic
    /// tool card would show. Nil for any other tool (which keeps the normal row) and for a call
    /// carrying no plan text. The plan is on the call input, so the card shows whether or not the
    /// user has approved it yet. In the transcript the card collapses to the plan's Goal section
    /// (when it states one), so a page-long plan doesn't bury the turns around it.
    private func planCard(call: ToolCall) -> ExitPlanModeCard? {
        guard PlanReview.isPlanTool(call.name),
              let plan = PlanReview.plan(from: call.input)
        else { return nil }
        return ExitPlanModeCard(plan: plan, collapsible: true)
    }

    /// The pretty card for a *completed* AskUserQuestion whose result records the user's
    /// choices, or nil when this isn't that (wrong tool, still pending, errored, or an
    /// unexpected result shape) — in which case the row falls back to a normal tool card.
    private func answeredQuestionCard(call: ToolCall, result: ToolResult?) -> AskUserQuestionResultCard? {
        guard AskUserQuestion.matches(toolName: call.name),
              let result, !result.isError,
              let questions = AskUserQuestion.questions(from: call.input)
        else { return nil }
        let answers = AskUserQuestion.answers(in: Self.resultText(result.content), for: questions)
        guard !answers.isEmpty else { return nil }
        return AskUserQuestionResultCard(questions: questions, answers: answers)
    }

    // MARK: - Thinking

    @ViewBuilder
    private func thinkingRow(_ text: String) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Rectangle().fill(.quaternary).frame(width: 2).cornerRadius(1)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "sparkles").font(.caption2).foregroundStyle(.tertiary)
                    Text(trimmed)
                        .font(.callout).italic().foregroundStyle(.secondary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                }
            }
            .padding(.vertical, 1)
        }
    }

    // MARK: - Thinking tokens (advanced detail)

    /// The live "thinking tokens" meter: the running token estimate of the model's current
    /// reasoning, the latest per-ping change, and the elapsed time — coalesced by the
    /// projection into one row that updates as it thinks. A debug-level row, so it shows only
    /// when "advanced detail" is on, alongside the other diagnostic tallies.
    private func thinkingTokensRow(total: Int, delta: Int, elapsed: TimeInterval) -> some View {
        label("brain", Self.thinkingTokensText(total: total, delta: delta, elapsed: elapsed), .secondary)
    }

    /// "Thinking · 1.4k tokens (+50) · 12.3s" — the cumulative estimate (compacted past 999
    /// into `n.nk`), the latest delta when it's a real increase, and the elapsed time.
    static func thinkingTokensText(total: Int, delta: Int, elapsed: TimeInterval) -> String {
        var text = "Thinking · \(TokenFormatting.short(total)) tokens"
        if delta > 0 { text += " (+\(TokenFormatting.short(delta)))" }
        return text + " · \(TokenFormatting.elapsed(elapsed))"
    }

    // MARK: - Tool call / result

    /// The Claude CLI closes a still-pending `tool_use` with one canonical boilerplate result when a
    /// call is cancelled out from under the model — chiefly when the user interrupts the turn while
    /// the call is in flight. Shown verbatim it reads as a permission denial that never happened
    /// ("The user doesn't want to proceed with this tool use…") — misleading for a call the user
    /// approved (or that was pre-allowed and never prompted) and then stopped. Map it to a short
    /// factual note; nil for every real result. (Genuine Nucleic denials carry Nucleic's own
    /// messages — "The user denied…", "The user cancelled the run." — and pass through untouched.)
    nonisolated static func canceledResultNote(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("The user doesn't want to proceed with this tool use")
            || trimmed.hasPrefix("[Request interrupted by user")
        else { return nil }
        return "Interrupted — the run was stopped while this call was in flight."
    }

    private func toolResultRow(_ result: ToolResult) -> some View {
        let raw = Self.resultText(result.content)
        let canceled = Self.canceledResultNote(raw)
        let isError = result.isError && canceled == nil
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: canceled != nil
                ? "stop.circle"
                : isError ? "exclamationmark.triangle.fill" : "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.tertiary))
                .frame(width: 15)
            Text(canceled ?? raw)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                .lineLimit(4)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
    }

    /// Renders a one-line tool summary as inline Markdown, so a model-written line can carry
    /// `code` spans — a command, file, or symbol set monospaced — the way assistant prose does.
    /// Only inline constructs apply on a single line (emphasis, links, `code`); a parse failure
    /// falls back to the plain string. Same `.inlineOnlyPreservingWhitespace` path `MarkdownText`
    /// uses, so a backtick span reads identically in a summary line and in chat.
    static func inlineMarkdown(_ string: String) -> AttributedString {
        let key = string as NSString
        if let hit = inlineMarkdownCache.object(forKey: key) { return hit.value }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        // Fall back to the plain string on parse failure — it renders identically.
        let parsed = (try? AttributedString(markdown: string, options: options)) ?? AttributedString(string)
        inlineMarkdownCache.setObject(InlineMarkdownBox(parsed), forKey: key)
        return parsed
    }

    /// Inline-Markdown cache for tool summary lines. `AttributedString(markdown:)` is a
    /// synchronous parse run once per summary line, and the same lines recur across
    /// re-renders and when a subagent card is (re)expanded — memoize so a large stream of
    /// tool rows doesn't re-parse every line. Independent of font (callers apply it), so the
    /// source string is a complete key. Mirrors `MarkdownText`'s inline cache; bounded, and
    /// `NSCache` also evicts under memory pressure.
    private final class InlineMarkdownBox { let value: AttributedString; init(_ v: AttributedString) { self.value = v } }
    private static let inlineMarkdownCache: NSCache<NSString, InlineMarkdownBox> = {
        let cache = NSCache<NSString, InlineMarkdownBox>()
        cache.countLimit = 16384
        return cache
    }()

    nonisolated static func toolIcon(_ name: String) -> String {
        switch name {
        case "Bash": "terminal"
        case "Read": "doc.text"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": "pencil"
        case "Grep", "Glob": "magnifyingglass"
        case "Task", "Agent", MCPApprovalServer.qualifiedOrchestraWorkerToolName,
            MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName: "person.2"
        case "WebFetch", "WebSearch": "globe"
        // MCP tool discovery — a puzzle piece rather than the plain magnifying glass, so it
        // doesn't read as another code search.
        case ToolSearchOutput.toolName: "puzzlepiece.extension"
        case "TodoWrite", "TaskCreate", "TaskUpdate": "checklist"
        case ExitPlanMode.toolName, PlanReview.toolName, PlanReview.qualifiedToolName:
            "list.bullet.clipboard"
        // A host_exec run on the macOS host, outside the sandbox — the desktop glyph the
        // approval card and the in-chat `HostExecToolCard` use, so it reads alike everywhere.
        case MCPApprovalServer.qualifiedHostExecToolName: "desktopcomputer"
        // The VM/container tools each get their own glyph — a screen for computer-use, a box
        // for a container — so they don't all collapse into the generic wrench.
        default: SandboxToolDisplay.icon(for: name) ?? "wrench.and.screwdriver"
        }
    }

    /// The tool name as it should read in a card headline: the pretty label for Nucleic's own
    /// VM/container tools ("macOS VM" rather than `mcp__nucleic__mac_vm_exec`), and the tool
    /// name unchanged for everything else.
    nonisolated static func toolLabel(_ name: String) -> String {
        SandboxToolDisplay.label(for: name) ?? name
    }

    /// The single most informative argument of a tool call, for the compact row. File
    /// paths render relative to `root` (the project working directory) when given.
    ///
    /// The per-tool parsing lives in `SessionActivity.detail(forTool:input:relativeTo:)` — the
    /// same vocabulary the Workers panel's live line uses — so a worker's row and its transcript
    /// name the call the same way. Only the last-resort JSON compaction is app-side: it's a
    /// rendering convenience for a row, not part of what a tool call *is*.
    nonisolated static func toolDetail(
        _ call: ToolCall, relativeTo root: String? = nil
    ) -> String? {
        if let detail = SessionActivity.detail(
            forTool: call.name, input: call.input, relativeTo: root) {
            return detail
        }
        let compacted = compact(call.input)
        return compacted.isEmpty ? nil : HeuristicSummary.relativizePaths(compacted, relativeTo: root)
    }

    /// Human-readable tool-result text: a plain string, the joined text of an MCP
    /// content array, or the canonical JSON as a last resort.
    nonisolated static func resultText(_ value: JSONValue) -> String {
        if let string = value.stringValue { return string }
        if let array = value.arrayValue {
            let texts = array.compactMap { $0["text"]?.stringValue }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        let canonical = value.canonicalString()
        return canonical == "null" ? "" : canonical
    }

    /// Whether `resultText(value)` would be non-empty, WITHOUT materializing it. `resultText`
    /// allocates the full joined string (or runs a whole JSONEncoder pass for structured
    /// content) — a real cost for a multi-megabyte tool result. Collapsed rows only need
    /// existence (does the chevron show? is the row expandable?), and every row in an
    /// expanded group/subagent stream evaluates that on every render, so this must stay O(1)
    /// in the result's size. Structured values are treated as printable from their top-level
    /// shape; the expanded branch rechecks materialized text, so a rare false promise (such as
    /// one empty MCP text part) degrades to an empty disclosure without scanning the array.
    nonisolated static func resultHasText(_ value: JSONValue) -> Bool {
        if let string = value.stringValue { return !string.isEmpty }
        // Everything else prints as canonical JSON: only `null` canonicalizes to "null"
        // (a bare string was already handled above), which `resultText` maps to "". A structured
        // MCP array containing exactly one empty `text` part can therefore show a harmless
        // disclosure that resolves empty; avoiding a payload-shaped array scan here is the more
        // important collapsed-row contract.
        return !value.isNull
    }

    /// The most characters of a tool result / subagent report a card lays out when revealed.
    /// A revealed `Text` is laid out synchronously on the main thread even when its surrounding
    /// history is virtualized; at multi-megabyte size that still freezes the visible segment.
    /// 100k characters keeps ordinary output intact (the full text remains on the item).
    nonisolated static let outputDisplayCap = 100_000

    /// `text` bounded to `outputDisplayCap` characters for rendering, plus how many were
    /// elided (0 when it fit — the common case, which returns the original string untouched).
    /// The size probe uses `utf8.count` (O(1) on native strings) so an un-capped result
    /// costs nothing; only an actually-huge string pays the bounded prefix copy.
    nonisolated static func cappedOutput(_ text: String) -> (text: String, elided: Int) {
        guard text.utf8.count > outputDisplayCap else { return (text, 0) }
        let shown = String(text.prefix(outputDisplayCap))
        return (shown, text.utf8.count - shown.utf8.count)
    }

    @ViewBuilder
    private func rawEventBody(_ event: AgentEvent) -> some View {
        switch event.kind {
        case .sessionStarted(let s):
            label("play.circle", "Session started · \(s.model)", .secondary)
        case .userText(let chunk):
            // A prompt Nucleic sent *for* the user — the pull-request handoffs — reads as a card
            // naming what was handed over, not as a bubble of words they appear to have typed.
            // Every other message is an ordinary bubble.
            if let handoff = PullRequestHandoff.split(chunk.text) {
                PullRequestHandoffCard(
                    handoff: handoff.handoff, body: handoff.body,
                    onRevert: onRevert.map { revert in { revert(event.seq) } })
                    .padding(.vertical, 4)
            } else {
                // Set the user's message apart from the surrounding turn with extra
                // breathing room above and below the bubble. (NonResponsePadding adds
                // the rest, since the user turn is also non-response text.)
                UserMessageBubble(
                    text: chunk.text,
                    // Older builds copied the chat-creation decision onto every follow-up event.
                    // Canonical opening prompts are sequence 1, so suppress those stale duplicates
                    // when replaying an existing transcript as well as preventing new ones at write time.
                    routing: event.seq == 1 ? chunk.routing : nil,
                    worktreeRoot: store.openSession?.worktreePath,
                    onRevert: onRevert.map { revert in { revert(event.seq) } })
                    .padding(.vertical, 4)
            }
        case .assistantText(let chunk) where !chunk.isPartial:
            // Only reached for replayed transcripts not run through the projection.
            MarkdownText(markdown: chunk.text).textSelection(.enabled)
        case .assistantText, .thinking, .toolCallStarted, .toolCallInputDelta, .toolCallCompleted:
            EmptyView()  // handled by the projection
        case .toolResult(let result):
            toolResultRow(result)
        case .fileChange(let change):
            // Codex reports its native writes as standalone `fileChange` events rather than
            // Claude-style Edit/Write tool lifecycles; the projection normalizes those to the same
            // synthetic `Edit` card, so this branch is only reached by a surface that renders raw
            // events without the projection. Built from the shared call so the two agree.
            ToolCallRow(
                call: TranscriptProjection.fileChangeCall(change, seq: event.seq),
                result: nil,
                finished: true,
                worktreeRoot: store.openTranscriptWorktreeRoot)
        case .approvalRequested(let request):
            label("pause.circle", "Approval requested: \(request.title)", palette.logAttention)
        case .approvalResolved(let resolved):
            resolvedByLabel(resolved.decidedBy)
        case .usage(let usage):
            label("chart.bar", usageText(usage), .secondary)
        case .rateLimit(let rl):
            label("hourglass", "Rate limit: \(rl.rateLimitType ?? "?") \(rl.status ?? "")", .secondary)
        case .codexUsage(let usage):
            let peak = usage.peakUtilization.map { "\(Int($0.rounded()))%" } ?? "—"
            label("gauge.with.dots.needle.67percent", "Codex usage: \(peak)", .secondary)
        case .turnCompleted:
            label("circle.dotted", "Turn completed", .secondary)
        case .runFinished(let finished):
            // A run that dead-ends on authentication (a fatal "Not logged in" / expired OAuth)
            // arrives as an errored result carrying the reason in `finalText` — there is no separate
            // `.error` event to catch — so surface the same one-click "Log in" row here rather than a
            // bare "Run errored" line.
            if finished.waitingOnBackground,
               finished.outcome == .completed || finished.outcome == .maxTurns {
                // Not an ending — the turn only stepped aside for an armed watch, and a checkered
                // flag every time one is armed fills the scrollback with false finishes. The live
                // version of this state is the composer's "Monitoring…" card. The projection drops
                // the item outright (an invisible row still claims its inter-row gap); this covers
                // the surfaces that render raw events without it.
                EmptyView()
            } else if finished.outcome == .errored,
                      let text = finished.finalText, Self.isAuthError(text) {
                AuthErrorRow(rawMessage: text, onLogin: onLogin)
            } else {
                switch finished.outcome {
                case .interrupted:
                    if finished.interruptionReason == .sendQueuedMessages {
                        label("hand.raised.circle", "Run interrupted", palette.logAttention)
                    } else {
                        // A deliberate manual stop, not a failure: stop-sign octagon in amber.
                        label("octagon", "Run stopped", palette.logAttention)
                    }
                case .errored:
                    label("exclamationmark.triangle", "Run errored", palette.logDanger)
                case .completed:
                    label("flag.checkered", "Run completed", palette.logSuccess)
                case .maxTurns:
                    label("flag.checkered", "Run maxTurns", palette.logSuccess)
                }
            }
        case .error(let error):
            // An authentication failure (an expired/missing Claude Code login, or a bad
            // API key) reads as a friendly "log in" prompt with a one-click button rather
            // than the raw "claude exited… 401…" line.
            if Self.isAuthError(error.message) {
                AuthErrorRow(rawMessage: error.message, onLogin: onLogin)
            } else {
                label("exclamationmark.triangle", error.message, palette.logDanger)
            }
        case .note(let note) where note.vmMonitor:
            // A "VM opened" note reads as a one-click prompt to surface the monitor panel for this
            // chat, rather than a plain log line — the VM-side sibling of the auth-error "Log in" row.
            VMMonitorNoteRow(text: note.text, icon: note.icon ?? "display", onOpen: onOpenVMMonitor)
        case .note(let note) where note.processStall.map({ $0.resolution == nil }) ?? false:
            // A "host command looks hung" alert. The decision lives in the composer's glass
            // (`ProcessStallBar`), beside the send button and out of the scroll — this row is the
            // record of it having been raised, in amber so it still reads as the notable moment it
            // was. Its resolution note follows as an ordinary line.
            label("exclamationmark.triangle.fill", note.text, palette.attention)
        case .note(let note) where store.resuscitationRedoPrompt(for: event.sessionID)?
            .announces(noteSeq: event.seq, icon: note.icon) == true:
            // A takeover's question (B7): the note that announced it, with the two answers under
            // it. The card goes away once the question is answered.
            VStack(alignment: .leading, spacing: 8) {
                label(note.icon ?? ResuscitationRedoPrompt.noteIcon, note.text, .secondary)
                if let prompt = store.resuscitationRedoPrompt(for: event.sessionID) {
                    RedoAskCard(prompt: prompt)
                }
            }
        case .note(let note):
            label(note.icon ?? "arrow.triangle.branch", note.text, .secondary)
        case .raw(let raw):
            label("questionmark.circle", "[\(event.nativeType ?? "?")] \(Self.compact(raw.native))", .secondary)
        case .stepStarted, .stepCompleted:
            EmptyView()  // A4 step markers: runtime bookkeeping, not a transcript row
        }
    }

    private func label(_ icon: String, _ text: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).font(.caption).foregroundStyle(color).frame(width: 16)
            Text(text).font(.callout).foregroundStyle(color).lineLimit(3).textSelection(.enabled)
        }
    }

    /// "Resolved by <device> <fingerprint>", with the identity fingerprint in a dimmer
    /// monospaced run so the device name reads first and the key id stays legible but
    /// secondary. A bare sentinel responder ("always-rule", "system") renders name-only.
    private func resolvedByLabel(_ decidedBy: String) -> some View {
        let parts = ResponderLabel.split(decidedBy)
        var text = Text("Resolved by \(parts.name)").foregroundStyle(AppTheme.softText)
        if let fingerprint = parts.fingerprint {
            let fp = Text(fingerprint).font(.callout.monospaced())
                .foregroundStyle(AppTheme.softTextDim)
            text = Text("\(text)  \(fp)")
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "arrow.right.circle").font(.caption)
                .foregroundStyle(AppTheme.softText).frame(width: 16)
            text.font(.callout).lineLimit(2).textSelection(.enabled)
        }
    }

    nonisolated static func compact(_ value: JSONValue) -> String {
        let string = value.canonicalString()
        if string == "{}" || string == "null" { return "" }
        return String(string.prefix(160))
    }

    /// Whether an error message looks like an authentication failure — the family of 401s
    /// the user fixes by logging in again (an expired/missing Claude Code OAuth login, or a
    /// bad API key). Matched on the message text since it arrives synthesized from CLI
    /// stderr or an `api_retry` event, not as a structured status code.
    nonisolated static func isAuthError(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("401")
            || m.contains("authentication_error")
            || m.contains("invalid authentication")
            || m.contains("invalid x-api-key")
            || m.contains("invalid bearer token")
            || m.contains("oauth token has expired")
            || m.contains("oauth session expired")
            || m.contains("session expired")
            || m.contains("could not be refreshed")
            || m.contains("failed to authenticate")
            || m.contains("unauthorized")
            || m.contains("not logged in")
            // Grok's signed-out turn: "Not signed in. To authenticate without a browser, run:
            // grok login --device-code …" — the whole text arrives as one error message.
            || m.contains("not signed in")
            || m.contains("please run /login")
            || m.contains("please run `/login`")
            || m.contains("run /login")
            || m.contains("run `grok login`")
            // ACP agents answer a signed-out session with JSON-RPC -32000 "Authentication required"
            // (Antigravity's `agy`), whose Log in row starts `agy`'s own sign-in.
            || m.contains("authentication required")
    }

    /// Whether an event, rendered on its own, is an auth-failure "log in" prompt row (either an
    /// `.error` whose message reads as an auth failure, or a run that dead-ended on one).
    nonisolated static func isAuthPromptEvent(_ kind: AgentEvent.Kind) -> Bool {
        switch kind {
        case .error(let error):
            return isAuthError(error.message)
        case .runFinished(let finished):
            return finished.outcome == .errored && (finished.finalText.map(isAuthError) ?? false)
        default:
            return false
        }
    }

    /// Whether a note marks a completed sign-in — the resolution signal that retires earlier auth
    /// artifacts. Covers both the local flow's "… sign-in complete …" note and the remote
    /// (phone-brokered) flow's "<device> signed in to <provider> on this host." audit line, so a
    /// sign-in driven from a paired phone clears the Mac's "Log in" row the same as a local one
    /// (`AppStore.remoteAgentLoginSucceeded` / `loginClaude` / `loginCodex`).
    nonisolated static func isAuthResolvedNote(_ text: String) -> Bool {
        text.range(of: "sign-in complete", options: .caseInsensitive) != nil
            || text.range(of: "signed in to", options: .caseInsensitive) != nil
    }

    /// Drop auth artifacts a later successful sign-in has made stale: the "Unauthenticated — log in
    /// to continue." row (with its Log in button) and the "Opening … sign-in in your browser…"
    /// progress note that precede the newest sign-in-completion note. The completion note itself and
    /// any *newer* auth failure (a sign-in that later lapsed again) are kept, so the affordance still
    /// appears when it's actually needed.
    nonisolated static func hidingResolvedAuthArtifacts(
        _ items: [TranscriptItem]
    ) -> [TranscriptItem] {
        var resolvedSeq: UInt64?
        for item in items {
            guard case .event(let event) = item, case .note(let note) = event.kind,
                  isAuthResolvedNote(note.text)
            else { continue }
            resolvedSeq = max(resolvedSeq ?? UInt64.min, event.seq)
        }
        guard let resolvedSeq else { return items }
        return items.filter { item in
            guard case .event(let event) = item, event.seq < resolvedSeq else { return true }
            if case .note(let note) = event.kind,
               note.text.range(of: "sign-in in your browser", options: .caseInsensitive) != nil {
                return false
            }
            return !isAuthPromptEvent(event.kind)
        }
    }

    private func usageText(_ usage: Usage) -> String {
        var parts: [String] = []
        if let i = usage.inputTokens { parts.append("in \(i)") }
        if let r = usage.cachedInputTokens, r > 0 { parts.append("cache-read \(r)") }
        if let w = usage.cacheCreationInputTokens, w > 0 { parts.append("cache-write \(w)") }
        if let o = usage.outputTokens { parts.append("out \(o)") }
        if let cost = usage.costUSD { parts.append(String(format: "$%.4f", cost)) }
        return parts.joined(separator: " · ")
    }
}

/// The in-chat rendering for an authentication failure (a 401 from an expired/missing
/// Claude Code login or a bad API key). Replaces the raw "claude exited… 401…" line with
/// a friendly prompt and a one-click "Log in" button that asks Nucleic's credential broker to
/// launch the official Claude browser flow, with no terminal or manual CLI command.
/// The underlying error text stays reachable under "Details" for anyone debugging.
private struct AuthErrorRow: View {
    @Environment(\.appPalette) private var palette
    let rawMessage: String
    let onLogin: (() -> Void)?
    @State private var showingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.caption).foregroundStyle(palette.attention).frame(width: 16)
                Text("Unauthenticated — log in to continue.")
                    .font(.callout).foregroundStyle(palette.attention)
                    .textSelection(.enabled)
            }
            HStack(spacing: 12) {
                if let onLogin {
                    Button(action: onLogin) {
                        Label("Log in", systemImage: "key.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(palette.accent)
                }
                Button {
                    // Un-animated: a height-changing disclosure inside the transcript
                    // (see ToolCallRow's tap handler for the full rationale).
                    showingDetails.toggle()
                } label: {
                    Text(showingDetails ? "Hide details" : "Details")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 22)
            if showingDetails {
                Text(rawMessage)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
                    .padding(.leading, 22)
            }
        }
    }
}

/// The in-chat rendering for a "VM opened" note — the one-time line the backend drops when an agent
/// first boots a macOS or Linux guest for this session. Instead of a plain log row it shows the note
/// text with a one-click "Open VM Monitor" button that surfaces the monitor panel for the chat (so the
/// user can watch the guest's screen). The VM-side sibling of `AuthErrorRow`'s "Log in" button; the
/// button is absent (`onOpen == nil`) when no panel host is wired, degrading to a plain line.
private struct VMMonitorNoteRow: View {
    @Environment(\.appPalette) private var palette
    let text: String
    let icon: String
    let onOpen: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon)
                .font(.caption).foregroundStyle(.secondary).frame(width: 16)
            Text(text)
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(2).textSelection(.enabled)
            if let onOpen {
                Button(action: onOpen) {
                    Label("Open VM Monitor", systemImage: "display")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(palette.accent)
            }
            Spacer(minLength: 0)
        }
    }
}

/// A sent (user) message bubble, right-aligned, with a "revert to here" arrow tucked
/// beneath it that reveals on hover. Tapping the arrow asks to wipe this message and
/// everything after it and drop the text back into the composer to edit (see
/// `AppStore.revertOpenSession`). The arrow is absent (`onRevert == nil`) while a turn runs.
private struct UserMessageBubble: View {
    @Environment(\.appPalette) private var palette
    @AppStorage(TranscriptDisplay.showPurposeDiagnosticsKey)
    private var showPurposeDiagnostics = false
    /// The user's own text, with any attachment reference block split back out (see
    /// `AttachmentMaterializer.split`) so it renders as previews rather than a raw path list.
    let text: String
    /// Immutable purpose/model provenance captured when this turn was sent. Older and manually
    /// routed messages have none and render exactly as they did before.
    let routing: PromptRoutingDecision?
    /// Attachment paths (relative to `worktreeRoot`) pulled out of the raw message, rendered
    /// as inline image previews / file cards beneath the bubble. Empty for an ordinary message.
    let attachmentPaths: [String]
    /// Session worktree the attachment paths resolve against, so the actual image can be shown.
    /// `nil` (or a since-cleaned file) degrades to a name/type card rather than a broken image.
    let worktreeRoot: String?
    let onRevert: (() -> Void)?
    /// What this message typesets collapsed vs. expanded, resolved once at construction
    /// rather than rescanned by every render (see `UserMessageDisplay`).
    private let display: UserMessageDisplay
    @State private var hovering = false
    @State private var expanded = false
    /// Lines a capped expansion leaves out. Counting them walks the whole omitted
    /// remainder, so it happens once — on the tap that reveals the note — never per render.
    @State private var hiddenLines = 0

    init(
        text rawText: String, routing: PromptRoutingDecision?,
        worktreeRoot: String?, onRevert: (() -> Void)?
    ) {
        let split = AttachmentMaterializer.split(augmentedMessage: rawText)
        self.text = split.text
        self.display = UserMessageDisplay.resolve(split.text)
        self.routing = routing
        self.attachmentPaths = split.attachmentPaths
        self.worktreeRoot = worktreeRoot
        self.onRevert = onRevert
    }

    /// What the bubble actually hands to CoreText in its current state.
    private var displayText: String {
        expanded ? display.expandedText : display.collapsedText
    }
    /// Measured heights of the message clipped to `collapsedLineLimit` vs. unbounded. The
    /// limit only hides something — and the toggle is only meaningful — when the unbounded
    /// text is actually taller. Without this the button could appear yet toggle nothing.
    @State private var collapsedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    private var isTruncated: Bool {
        display.certainlyLong || fullHeight > collapsedHeight + 0.5
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            if !attachmentPaths.isEmpty {
                // Attachments read above the caption, mirroring how a screenshot + question is
                // usually posed. Each resolves against the worktree for a live image preview.
                VStack(alignment: .trailing, spacing: 6) {
                    ForEach(attachmentPaths, id: \.self) { path in
                        AttachmentPreview(relativePath: path, worktreeRoot: worktreeRoot)
                    }
                }
                .padding(.bottom, text.isEmpty ? 0 : 3)
            }
            // An attachment-only message (files dropped in with no prose) shows just the
            // previews above — no empty bubble.
            if !text.isEmpty {
                HStack {
                    Spacer(minLength: 40)
                    Text(displayText)
                        .lineSpacing(4)
                        .foregroundStyle(AppTheme.primaryText)
                        .textSelection(.enabled)
                        .lineLimit(
                            display.isLong && !expanded
                                ? UserMessageDisplay.collapsedLineLimit : nil)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(palette.accent.opacity(0.22), in: .rect(cornerRadius: 10))
                        .background {
                            if display.isLong && !display.certainlyLong { truncationProbe }
                        }
                        .frame(alignment: .trailing)
                }
            }
            if expanded, hiddenLines > 0 {
                omittedNote
            }
            if showPurposeDiagnostics, let routing {
                promptRoutingNote(routing)
            }
            if isTruncated {
                Button {
                    // Counted here rather than in `resolve` so the walk over the omitted
                    // remainder — the one unbounded pass over a multi-megabyte paste —
                    // happens once per bubble, on demand, instead of on every render.
                    if !expanded, hiddenLines == 0 { hiddenLines = display.omittedLineCount() }
                    // Un-animated: a height-changing disclosure inside the transcript
                    // (see ToolCallRow's tap handler for the full rationale).
                    expanded.toggle()
                } label: {
                    Text(expanded ? "Show less" : "Show more")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 2)
            }
            if let onRevert {
                Button(action: onRevert) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 2)
                }
                .buttonStyle(.plain)
                .help("Revert to here: delete this and all later messages and put this message "
                    + "back in the composer to edit. The agent forgets the reverted turns; your files are left as-is.")
                .opacity(hovering ? 1 : 0)
            }
        }
        .onHover { hovering = $0 }
        .animation(.easeInOut(duration: 0.12), value: hovering)
    }

    /// The tail of a capped expansion, so a bubble never silently swallows part of what was
    /// sent. Expanding a pasted-log-sized message stops at `expandedCharacterCount` — this
    /// says how much is still below — and the copy button keeps the whole message reachable
    /// without going through the destructive revert arrow.
    private var omittedNote: some View {
        HStack(spacing: 6) {
            Text(hiddenLines == 1
                ? "and 1 more line…"
                : "and \(hiddenLines.formatted()) more lines…")
                .font(.caption)
                .foregroundStyle(.secondary)
            CopyButton(text: text, help: "Copy the full message", size: 9)
        }
        .padding(.trailing, 2)
    }

    /// A deliberately quiet audit line under the user's bubble. It stays expanded because the
    /// point is transparency, not another inspector users must discover; ordinary/manual turns
    /// omit the row entirely. The immutable decision came from the transcript event, so the model
    /// and explanation remain those that applied to this turn even if routing changes later.
    private func promptRoutingNote(_ decision: PromptRoutingDecision) -> some View {
        let purpose = PromptPurpose(rawValue: decision.purpose)?.displayName ?? decision.purpose
        let level = IntelligenceLevel(rawValue: decision.level)?.displayName
            ?? String(decision.level)
        let model = ModelCatalog.displayName(decision.model)
        let effort = ModelCatalog.effortDisplayName(decision.effort)
        return VStack(alignment: .trailing, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption2)
                Text("Purpose: \(purpose) · \(level) → \(model) · \(effort)")
                    .font(.caption.weight(.medium))
            }
            Text("Why: \(decision.reason)")
                .font(.caption2)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: 560, alignment: .trailing)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Inferred purpose \(purpose). Chose \(model), \(effort), at \(level). \(decision.reason)")
    }

    /// Hidden copies of the message — one clipped to `collapsedLineLimit`, one unbounded —
    /// laid out as a background so they share the bubble's text width and wrap identically.
    /// Their measured heights tell us whether collapsing actually hides any lines.
    private var truncationProbe: some View {
        ZStack {
            probeText(limit: UserMessageDisplay.collapsedLineLimit)
                .background(GeometryReader { g in
                    Color.clear.preference(key: CollapsedHeightKey.self, value: g.size.height)
                })
            probeText(limit: nil)
                .background(GeometryReader { g in
                    Color.clear.preference(key: FullHeightKey.self, value: g.size.height)
                })
        }
        .hidden()
        .onPreferenceChange(CollapsedHeightKey.self) { collapsedHeight = $0 }
        .onPreferenceChange(FullHeightKey.self) { fullHeight = $0 }
    }

    /// A measurement-only copy of the bubble text, matching the visible text's spacing and
    /// padding so its wrapped height matches what the user sees.
    ///
    /// `fixedSize(vertical:)` is load-bearing: the probe rides as a `.background` of the *already
    /// line-limited* visible text, so the background is proposed that clamped height. Without this,
    /// the unbounded (`limit == nil`) copy would be squeezed into the clamped height and truncate —
    /// reporting the *collapsed* height as the full height, leaving `isTruncated` permanently false
    /// and the "Show more" button hidden even while the text is clipped. Taking the ideal vertical
    /// size lets it measure the true full height; horizontal stays flexible so it still wraps at the
    /// bubble's width.
    private func probeText(limit: Int?) -> some View {
        Text(text)
            .lineSpacing(4)
            .lineLimit(limit)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// What a sent-message bubble typesets in each state, resolved once per message rather than
/// rescanned on every render.
///
/// Both bounds exist for one reason: a pasted-log-sized message must never reach CoreText
/// whole. Collapsed, the bubble clips to `collapsedLineLimit` lines anyway, so it typesets only
/// a prefix comfortably past the clip. Expanded, it typesets a much larger — but still bounded —
/// prefix and reports how many lines it left out. Handing the whole message to the typesetter is
/// what pinned the main thread: a hidden probe laid out the entire text unbounded and a
/// pasted-log-sized message froze the UI for seconds per layout pass (hang-reports 2026-07-21,
/// 100% of samples in `truncationProbe`). Nobody reads four megabytes inside a chat bubble, and
/// the bubble's copy button keeps the full text one click away.
///
/// The thresholds are compared against the message's UTF-8 size, which is `O(1)` on a native
/// `String` and never smaller than its character count — so a multi-byte message can only be
/// judged long *sooner*, never later, and the measurement probe still has the final say over
/// whether the toggle appears at all.
struct UserMessageDisplay {
    /// Collapsed bubbles show at most this many lines before a "Show more". A message only
    /// counts as "long" (and gets the toggle) once it would overflow this.
    static let collapsedLineLimit = 12
    /// A cheap pre-check so most messages never pay for the measurement probe: only text past
    /// this size or newline count can *plausibly* exceed `collapsedLineLimit` lines. Necessary
    /// but not sufficient — a 700-character message can still wrap to fewer than 12 lines.
    static let probeCharacterCount = 700
    /// Past this size the message can never fit in `collapsedLineLimit` lines (the bubble wraps
    /// well under 300 characters per line), so it skips the probe, gets the toggle
    /// unconditionally, and while collapsed renders only this much — the visible text is clipped
    /// to 12 lines regardless, so typesetting the rest behind the clip buys nothing.
    static let certainlyLongCharacterCount = 4_000
    /// Ceiling on what an *expanded* bubble typesets. Roughly a few hundred wrapped lines: far
    /// past what the collapsed clip hides, far short of what stalls a layout pass.
    static let expandedCharacterCount = 20_000

    /// Long enough to *plausibly* overflow the collapsed clip; the bubble's probe confirms.
    let isLong: Bool
    /// Long enough that it certainly overflows, so the probe is skipped entirely.
    let certainlyLong: Bool
    /// What the collapsed bubble renders — a prefix, for a certainly-long message.
    let collapsedText: String
    /// What the expanded bubble renders: the whole message, unless it exceeds
    /// `expandedCharacterCount`, in which case a line-aligned prefix of it.
    let expandedText: String
    /// Everything `expandedText` leaves out. Empty when the expansion is complete.
    let omitted: Substring

    static func resolve(_ text: String) -> UserMessageDisplay {
        let size = text.utf8.count
        // Each `||` short-circuits away the scan below it for exactly the messages too big to
        // want scanning: past 4,000 bytes the newline count cannot change the answer, so the
        // only walks are over messages already known to be small.
        let certainlyLong = size > certainlyLongCharacterCount
            || newlineCount(in: text, upTo: 100) >= 100
        let isLong = certainlyLong || size > probeCharacterCount
            || newlineCount(in: text, upTo: collapsedLineLimit) >= collapsedLineLimit
        let collapsedText = certainlyLong
            ? String(text.prefix(certainlyLongCharacterCount))
            : text

        guard size > expandedCharacterCount else {
            return UserMessageDisplay(
                isLong: isLong, certainlyLong: certainlyLong,
                collapsedText: collapsedText, expandedText: text,
                omitted: text[text.endIndex...])
        }
        // Cut on a line boundary so the reveal doesn't stop mid-sentence. A first line longer
        // than the entire budget has no boundary to cut on and falls back to the flat prefix.
        let head = text.prefix(expandedCharacterCount)
        let cut = head.lastIndex(where: \.isNewline).map(text.index(after:)) ?? head.endIndex
        return UserMessageDisplay(
            isLong: isLong, certainlyLong: certainlyLong,
            collapsedText: collapsedText, expandedText: String(text[..<cut]),
            omitted: text[cut...])
    }

    /// Lines `expandedText` leaves out, counting a trailing unterminated line as one. This is
    /// the single unbounded walk over the message, so it is called on the tap that reveals the
    /// note rather than from `resolve` — never on a render path.
    func omittedLineCount() -> Int {
        guard !omitted.isEmpty else { return 0 }
        let terminated = Self.newlineCount(in: omitted, upTo: .max)
        return omitted.utf8.last == UInt8(ascii: "\n") ? terminated : terminated + 1
    }

    /// Newlines in `text`, giving up once `limit` have been seen — callers only ever ask
    /// "are there at least N?". Counted over UTF-8 rather than `Character`s on purpose:
    /// grapheme-breaking a multi-megabyte paste is precisely the per-render cost being avoided.
    /// `\r\n` counts once and a lone `\r` not at all, which no real message notices.
    static func newlineCount(in text: some StringProtocol, upTo limit: Int) -> Int {
        var count = 0
        for byte in text.utf8 where byte == UInt8(ascii: "\n") {
            count += 1
            if count >= limit { break }
        }
        return count
    }
}

private struct CollapsedHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct FullHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// One attachment shown beneath a user message: an inline thumbnail when it's an image whose
/// bytes are reachable in the session worktree, otherwise a file-type card (icon · name · type).
/// The card doubles as the fallback when an image can't be loaded — the file was cleaned up, or
/// we're viewing without the worktree — so a past message still records what was attached. When
/// the file is on disk the preview opens it in the default app on click.
private struct AttachmentPreview: View {
    /// Path relative to `worktreeRoot`, e.g. `.nucleic/attachments/<token>-shot.png`.
    let relativePath: String
    let worktreeRoot: String?

    /// Longest edge of an image preview; small images render at their natural size (never upscaled).
    private static let maxImageWidth: CGFloat = 260
    private static let maxImageHeight: CGFloat = 200

    @State private var image: NSImage?
    @State private var didAttemptLoad = false

    /// Original file name (materializer collision token stripped) for display.
    private var name: String { AttachmentMaterializer.displayName(forStoredPath: relativePath) }
    private var utType: UTType? { UTType(filenameExtension: (name as NSString).pathExtension) }
    private var isImage: Bool { utType?.conforms(to: .image) ?? false }
    /// Absolute file URL, when we know where the worktree is.
    private var fileURL: URL? {
        worktreeRoot.map { URL(fileURLWithPath: $0).appendingPathComponent(relativePath) }
    }
    private var fileExists: Bool {
        fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }
    /// A friendly type label — "PNG image", "PDF document", … — falling back to the uppercased
    /// extension (or plain "File") when the system has no description for the type.
    private var typeLabel: String {
        if let description = utType?.localizedDescription, !description.isEmpty { return description }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "File" : "\(ext.uppercased()) file"
    }

    var body: some View {
        Group {
            if let image {
                imagePreview(image)
            } else {
                fileCard
            }
        }
        .modifier(OpenAttachmentOnTap(url: fileExists ? fileURL : nil, name: name))
        .onAppear(perform: loadImageIfNeeded)
    }

    /// Load the image once, lazily, when the row scrolls in — and only if it's actually an
    /// image whose bytes are on disk. Anything else stays on the card path.
    private func loadImageIfNeeded() {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true
        guard isImage, fileExists, let fileURL else { return }
        image = NSImage(contentsOf: fileURL)
    }

    private func imagePreview(_ image: NSImage) -> some View {
        let size = displaySize(for: image)
        return VStack(alignment: .leading, spacing: 3) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppTheme.hairline, lineWidth: 1))
            nameAndType.frame(maxWidth: size.width, alignment: .leading)
        }
    }

    private var fileCard: some View {
        HStack(spacing: 9) {
            Image(nsImage: fileIcon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 30, height: 30)
            nameAndType
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(AppTheme.surface, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    /// File name over a smaller, dimmer type line — the "name and type in subtext" pairing used
    /// by both the card and the image caption.
    private var nameAndType: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name)
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(typeLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: 190, alignment: .leading)
    }

    /// The icon for a non-image file: the real Finder icon when the file is on disk, else a
    /// generic icon derived from the file's type.
    private var fileIcon: NSImage {
        if let fileURL, fileExists { return NSWorkspace.shared.icon(forFile: fileURL.path) }
        return NSWorkspace.shared.icon(for: utType ?? .data)
    }

    /// Fit the image within the preview bounds, preserving aspect ratio and never upscaling past
    /// its natural size, so the frame hugs the picture instead of letterboxing it.
    private func displaySize(for image: NSImage) -> CGSize {
        let natural = image.size
        guard natural.width > 0, natural.height > 0 else {
            return CGSize(width: Self.maxImageWidth, height: Self.maxImageHeight)
        }
        let scale = min(Self.maxImageWidth / natural.width, Self.maxImageHeight / natural.height, 1)
        return CGSize(width: natural.width * scale, height: natural.height * scale)
    }
}

/// Makes an attachment preview open its file in the default app on click — with a link cursor
/// and an "Open …" tooltip — but only when the file is actually reachable; a stale reference
/// stays inert (and just shows its name) rather than offering a dead click.
private struct OpenAttachmentOnTap: ViewModifier {
    let url: URL?
    let name: String

    func body(content: Content) -> some View {
        if let url {
            content
                .contentShape(Rectangle())
                .onTapGesture { NSWorkspace.shared.open(url) }
                .pointerStyle(.link)
                .help("Open \(name)")
        } else {
            content.help(name)
        }
    }
}

/// A tool call rendered as a self-contained rounded "card". The header (icon,
/// tool name, and the most informative argument) is always visible; the tool's
/// output is tucked inside and revealed on tap. Collapsed by default to keep the
/// transcript uncluttered — the output is opt-in detail, not baseline reading.
/// The compact **Skip** control shown on a still-running host/VM exec card (``ToolCallRow`` and
/// ``HostExecToolCard``). Tapping it abandons the call — the agent gets a "skipped" result and stops
/// blocking on what looks like a stuck command (see `AppStore.skipOpenSessionToolCall`). It's a quiet
/// bordered pill in the attention tint, an escape hatch beside the running spinner rather than a
/// primary action, and it latches to "Skipping…" on tap so the intent registers immediately even
/// though the row keeps spinning until the abandoned result actually lands.
struct SkipToolCallButton: View {
    @Environment(\.appPalette) private var palette
    let action: () -> Void
    @State private var skipped = false

    var body: some View {
        Button {
            guard !skipped else { return }
            skipped = true
            action()
        } label: {
            Label(skipped ? "Skipping…" : "Skip", systemImage: "forward.end.alt.fill")
                .font(.caption2.weight(.semibold))
                .labelStyle(.titleAndIcon)
                .foregroundStyle(skipped ? AnyShapeStyle(.tertiary) : AnyShapeStyle(palette.attention))
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background((skipped ? Color.secondary : palette.attention).opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(skipped)
        .help("Give up on this call — the agent stops waiting and moves on. Use if the process looks stuck.")
    }
}

private struct ToolCallRow: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    @Environment(\.transcriptInSubagent) private var inSubagent
    @Environment(\.lockLinesByToolCall) private var lockLinesByToolCall
    @AppStorage(TranscriptDisplay.summarizeToolCallsKey) private var summarizeToolCalls = true
    @AppStorage(TranscriptDisplay.showLockEventsKey) private var showLockEvents = true
    @AppStorage(TranscriptDisplay.toolSummaryScopeKey)
    private var toolSummaryScopeRaw = ToolSummaryScope.bashOnly.rawValue
    let call: ToolCall
    let result: ToolResult?
    let finished: Bool
    /// Bounded presentation prepared by `TranscriptProjectionWorker`. Nil is retained for small
    /// standalone surfaces that do not use the main projection pipeline.
    var presentation: ToolCardPresentation? = nil
    /// The project working directory, so the header's file path renders relative to it.
    var worktreeRoot: String? = nil
    /// When true, the row renders flush (no card background/border) because an
    /// enclosing `ToolGroupRow` supplies the single contiguous container.
    var inGroup: Bool = false
    /// Invoked when the user taps **Skip** on this still-running call — abandons the (apparently
    /// stuck) call so the agent stops blocking on it. `nil` hides the button; set only for the
    /// skippable host/VM exec tools while they're in flight.
    var onSkip: (() -> Void)? = nil
    @State private var expanded = false

    private var scope: ToolSummaryScope { ToolSummaryScope(rawValue: toolSummaryScopeRaw) ?? .bashOnly }

    /// For a lone, AI-eligible call (Bash always; others only under the "all" scope, and
    /// then only with more than one call to merge — so in practice Bash) the model's rewrite
    /// once it lands, or a loading placeholder until then — exactly as a one-family group
    /// card shows. A lone call summarizes identically to a one-call group; it renders in its
    /// own card only for display. Nil for grouped per-call rows (they keep their literal
    /// detail), and when summarization is off or the family isn't eligible — those keep the
    /// existing "ToolName detail" / `searchSummary` look.
    private var aiSummaryLine: SummaryLine? {
        // Nested subagent rows keep their literal detail — their AFM lines are never computed
        // (only the top-level conversation is summarized), so a placeholder would never resolve.
        guard !inGroup, !inSubagent, summarizeToolCalls else { return nil }
        if let family = presentation?.family {
            guard family.aiEligible(scope: scope) else { return nil }
            if family.isBash {
                return store.bashBlockLine(call.toolCallID).map(SummaryLine.ready)
                    ?? .pending(verb: family.verb)
            }
            if let line = store.toolFamilyLines(family.signature)?.first { return .ready(line) }
            return .pending(verb: family.verb)
        }
        guard let family = HeuristicSummary.families([call]).first,
              family.aiEligible(scope: scope) else { return nil }
        if family.isBash {
            // The block line is keyed by the block's stable id — for a lone call, its own id.
            return store.bashBlockLine(call.toolCallID).map(SummaryLine.ready)
                ?? .pending(verb: family.verb)
        }
        let signature = TranscriptProjection.toolGroupSignature([call])
        if let line = store.toolFamilyLines(signature)?.first { return .ready(line) }
        return .pending(verb: family.verb)
    }

    /// For a lone `Grep` rendered on its own (not inside a group card), the same
    /// "Searched for <pattern>" line the group headline uses — so a standalone search reads
    /// in plain language, with a regex alternation naturalized into "a, b, or c", rather
    /// than the raw "Grep <pattern>" tool label. Nil for other tools and for the raw per-call
    /// rows under an expanded group, which intentionally keep their literal detail.
    private var searchSummary: String? {
        if let prepared = presentation?.searchSummary, !inGroup { return prepared }
        guard !inGroup, call.name == "Grep" else { return nil }
        return HeuristicSummary.toolGroupLines([call], relativeTo: worktreeRoot)
            .first.map(HeuristicSummary.terminated)
    }

    /// Whether there's output worth revealing (a non-empty result, or any error) — the
    /// row's expandability, and the chevron's visibility. Deliberately does NOT build the
    /// output string: this runs for every row on every render (including the hundreds of
    /// collapsed rows a group expansion reveals), so it must stay O(1) in the result's
    /// size — `outputText` is only materialized once this row itself is expanded.
    private var hasOutput: Bool {
        if let presentation { return presentation.hasOutput }
        guard let result else { return false }
        return result.isError || TranscriptRow.resultHasText(result.content)
    }

    /// The output text to reveal, or `nil` when there's nothing worth showing
    /// (no result yet, or an empty non-error result) — in which case the row
    /// isn't expandable and shows no disclosure chevron. Materializes the full
    /// result string; only call on the expanded path (`hasOutput` gates cheaply).
    private var outputText: String? {
        guard let result else { return nil }
        let text = TranscriptRow.resultText(result.content)
        if text.isEmpty && !result.isError { return nil }
        return text
    }

    /// The lock-lifecycle lines folded onto this call (LOCKING §4), newest last, or empty when the
    /// "Show lock events" setting is off — so the lock reads as part of the edit instead of as a
    /// separate row that sorts after the call.
    private var lockLines: [NoteLock] {
        showLockEvents ? (lockLinesByToolCall[call.toolCallID] ?? []) : []
    }

    var body: some View {
        let expandable = hasOutput
        let locks = lockLines
        let content = VStack(alignment: .leading, spacing: 0) {
            header(hasOutput: expandable)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard expandable else { return }
                    // Deliberately NOT animated (here and in every transcript disclosure).
                    // Long histories are now segmented, but a height animation still changes the
                    // lazy document estimate once per frame and an expanded group can contain many
                    // eager children. That layout/commit storm stalled for seconds in the Jul 12
                    // spin report and was implicated in a permanent Jul 14 main-thread wedge.
                    // One un-animated pass is the cheap, safe shape.
                    expanded.toggle()
                }
            if !locks.isEmpty {
                LockLinesSection(locks: locks)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
            }
            // The full result string is built only here, for the one row actually opened.
            if expanded, let payload = presentation?.payload {
                Divider().overlay(palette.accent.opacity(0.14))
                AsyncToolOutput(payload: payload)
                    .padding(.horizontal, 10).padding(.vertical, 6)
            } else if expanded, let output = outputText {
                Divider().overlay(palette.accent.opacity(0.14))
                resultBody(output)
            }
        }
        if inGroup {
            content  // the block draws the card; rows stay flush so they read as one
        } else {
            content
                .background(palette.accent.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent.opacity(0.14), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func header(hasOutput: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: presentation?.icon ?? TranscriptRow.toolIcon(call.name))
                .font(.caption).foregroundStyle(palette.accent).frame(width: 15)
            if let aiSummaryLine {
                // An AI-eligible lone call (Bash) reads as its model rewrite once it lands,
                // matching the group card — with a loading placeholder until then so the
                // literal "Bash <command>" never flashes in for a line about to be rewritten.
                switch aiSummaryLine {
                case .ready(let text):
                    // A model rewrite may carry `code` spans (a command or symbol); render them
                    // as Markdown, matching the group card's summary lines.
                    Text(TranscriptRow.inlineMarkdown(text))
                        .font(.callout)
                        .foregroundStyle(AppTheme.primaryText)
                        .lineLimit(1).truncationMode(.middle)
                case .pending:
                    pendingPlaceholder
                }
            } else if let searchSummary {
                // A standalone search reads as the plain "Searched for …" line rather than
                // the "Grep <pattern>" tool label, matching the group card's phrasing.
                Text(searchSummary)
                    .font(.callout)
                    .foregroundStyle(AppTheme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
            } else {
                Text(presentation?.label ?? TranscriptRow.toolLabel(call.name))
                    .font(.callout.weight(.medium)).foregroundStyle(AppTheme.primaryText)
                if let detail = presentation?.detail
                    ?? TranscriptRow.toolDetail(call, relativeTo: worktreeRoot) {
                    Text(detail)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            if !finished, let onSkip {
                SkipToolCallButton(action: onSkip)
            }
            if !finished {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
            if hasOutput {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        // Cross-fade the headline when the heuristic placeholder is replaced by the AI line.
        .animation(.easeInOut(duration: 0.2), value: aiSummaryLine)
    }

    /// The loading stand-in for a lone summarized line whose AI text is still being
    /// generated: a muted bar (where the prose will land) plus a small spinner — the same
    /// look the group card uses, so a lone Bash call reads identically while it summarizes.
    private var pendingPlaceholder: some View {
        HStack(spacing: 7) {
            // Anchor the bar to a hidden line of the prose it stands in for: an empty
            // `.callout` glyph gives the placeholder the exact line height, leading, and
            // baseline of the real text, so the transcript doesn't jump vertically (or
            // re-align against the baseline) when the AI line replaces it. The visible bar
            // stays 10pt tall, centered in that text-sized box.
            Text(verbatim: " ")
                .font(.callout)
                .frame(width: 150)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.tertiary)
                        .frame(height: 10)
                        .opacity(0.45)
                )
            ProgressView().controlSize(.small).scaleEffect(0.6)
        }
    }

    @ViewBuilder
    private func resultBody(_ output: String) -> some View {
        // An interrupt-cancelled call's boilerplate result renders as a calm factual note, not as
        // the error-red "user doesn't want to proceed" scolding (see `canceledResultNote`).
        let canceled = TranscriptRow.canceledResultNote(output)
        let isError = result?.isError == true && canceled == nil
        // A huge output is laid out bounded (`outputDisplayCap`) — this visible segment lays the
        // Text synchronously, so an uncapped multi-MB result still freezes the app. The Markdown
        // sniff also runs on the capped text, not the whole string.
        let (shown, elided) = TranscriptRow.cappedOutput(canceled ?? output)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: canceled != nil
                ? "stop.circle"
                : isError ? "exclamationmark.triangle.fill" : "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.tertiary))
                .frame(width: 15)
            VStack(alignment: .leading, spacing: 6) {
                if !isError, shown.contains("```") {
                    // Tool output that comes back as Markdown (fenced code blocks, tables)
                    // renders formatted rather than as one flat monospaced blob.
                    MarkdownText(markdown: shown, bodySize: 12)
                } else {
                    Text(shown)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(isError ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                        .textSelection(.enabled)
                }
                if elided > 0 { TruncatedOutputNote(elided: elided) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }
}

/// Pretty rendering of a *completed* `AskUserQuestion` tool call. Once the user has
/// answered, the raw "AskUserQuestion {…}" card reads as opaque JSON; instead we show each
/// question with the option the user chose (and that option's description when the answer
/// matches a known label — free-text "Other" answers won't, so they show none). The answers
/// are recovered from the persisted tool result (`AskUserQuestion.answers(in:for:)`), so the
/// card survives transcript replay across app restarts. Mirrors `AskUserQuestionBar`'s look —
/// the question prompt set quiet, the chosen answer emphasized — so the answered card reads as
/// the settled form of the picker the user filled in.
private struct AskUserQuestionResultCard: View {
    @Environment(\.appPalette) private var palette
    let questions: [AskUserQuestion.Question]
    /// Chosen option labels keyed by question text (more than one for a multi-select).
    let answers: [String: [String]]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble")
                    .font(.caption).foregroundStyle(palette.accent).frame(width: 15)
                Text("You answered")
                    .font(.callout.weight(.medium)).foregroundStyle(AppTheme.primaryText)
                Spacer(minLength: 0)
            }
            ForEach(Array(questions.enumerated()), id: \.offset) { index, question in
                if index > 0 { Divider().overlay(palette.accent.opacity(0.12)) }
                questionRow(question)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent.opacity(0.14), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func questionRow(_ question: AskUserQuestion.Question) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let header = question.header, !header.isEmpty {
                Text(header.uppercased())
                    .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text(question.question)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let chosen = answers[question.question], !chosen.isEmpty {
                ForEach(Array(chosen.enumerated()), id: \.offset) { _, label in
                    answerRow(label, description: description(of: label, in: question))
                }
            } else {
                // An answered card only shows for questions that parsed an answer; this is the
                // honest fallback if one question in a multi-question ask somehow didn't.
                Text("No answer recorded")
                    .font(.callout).italic().foregroundStyle(.tertiary)
            }
        }
    }

    private func answerRow(_ label: String, description: String?) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(palette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.callout.weight(.semibold)).foregroundStyle(AppTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let description, !description.isEmpty {
                    Text(description)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// The chosen option's description, when the answer matches a known option label.
    private func description(of label: String, in question: AskUserQuestion.Question) -> String? {
        question.options.first { $0.label == label }?.description
    }
}

/// A worker/supervisor exchange rendered as the conversation it represents instead of the MCP JSON
/// that transports it. Worker references only occur in the supervisor's chat, where opening the
/// linked session lets the user inspect the question in context.
///
/// Question / reply / update bodies are routinely paragraphs long and a supervised wave carries one
/// per worker, so — like `SubagentCard` — the card collapses to a single header line by default and
/// reveals the full exchange on tap. The collapsed line carries the status badge and a one-line
/// preview so the transcript still reads without expanding anything.
private struct OrchestraExchangeCard: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    let exchange: ToolCardPresentation.OrchestraExchange

    @State private var expanded = false

    private let accent = AppTheme.orchestra

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture {
                    expanded.toggle()  // un-animated: see ToolCallRow's tap handler
                }
            if expanded {
                Divider().overlay(accent.opacity(0.18))
                content
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.22), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: headerIcon)
                    .font(.caption).foregroundStyle(accent).frame(width: 15)
                Text(headerTitle)
                    .font(.callout.weight(.medium)).foregroundStyle(AppTheme.primaryText)
                if let badge = headerBadge {
                    Text(badge.text)
                        .font(.caption)
                        .foregroundStyle(
                            badge.danger ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if !expanded, let preview = collapsedPreview {
                Text(MarkdownText.previewAttributed(preview))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 23)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private var headerTitle: String {
        switch exchange.kind {
        case .askedSupervisor: "Asked supervisor"
        case .repliedToWorker: "Replied to subagent"
        case .supervised: "Subagent updates"
        }
    }

    private var headerIcon: String {
        switch exchange.kind {
        case .askedSupervisor: "questionmark.bubble"
        case .repliedToWorker: "arrowshape.turn.up.left"
        case .supervised: "person.2"
        }
    }

    /// The one thing a collapsed card must not hide: whether the exchange is still waiting, failed
    /// to land, or reported a failure. Counts stand in for the rows a supervised wave hides.
    private var headerBadge: (text: String, danger: Bool)? {
        switch exchange.kind {
        case .askedSupervisor(_, let answer, let unavailable):
            if unavailable { return ("Supervisor unavailable", true) }
            return answer == nil ? ("Waiting", false) : nil

        case .repliedToWorker(_, _, _, let delivered, _, let grantedScope):
            if !delivered { return ("Not delivered", true) }
            // A widened scope is the badge-worthy part of an otherwise ordinary reply.
            return grantedScope.isEmpty ? nil : ("Scope \(grantedScope.count)", false)

        case .supervised(let events, let remainingRunning):
            var parts: [String] = []
            let failures = events.filter { $0.kind == .failed }.count
            if !events.isEmpty { parts.append("\(events.count)") }
            if failures > 0 { parts.append("\(failures) failed") }
            if remainingRunning > 0 { parts.append("\(remainingRunning) running") }
            guard !parts.isEmpty else { return nil }
            return (parts.joined(separator: " · "), failures > 0)
        }
    }

    /// A single line standing in for the hidden body — the question asked, the answer sent, or the
    /// workers a supervised wave heard from.
    private var collapsedPreview: String? {
        switch exchange.kind {
        case .askedSupervisor(let question, _, _):
            Self.oneLine(question)

        case .repliedToWorker(_, _, let answer, _, _, _):
            Self.oneLine(answer)

        case .supervised(let events, let remainingRunning):
            if events.isEmpty {
                remainingRunning == 0 ? "All subagents have reported." : "No new subagent updates."
            } else {
                Self.oneLine(
                    events.map { "\($0.task) — \(Self.eventLabel($0.kind).lowercased())" }
                        .joined(separator: ", "))
            }
        }
    }

    /// Collapses a multi-line body to its first non-empty line for the one-line preview; `Text`
    /// with `lineLimit(1)` would otherwise show a leading blank line as an empty preview.
    fileprivate static func oneLine(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let line, !line.isEmpty else { return nil }
        return line
    }

    fileprivate static func eventLabel(_ kind: ToolCardPresentation.OrchestraExchange.Event.Kind) -> String {
        switch kind {
        case .question: "Question"
        case .completed: "Report"
        case .failed: "Failed"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch exchange.kind {
        case .askedSupervisor(let question, let answer, let unavailable):
            exchangeBody(label: "Question", text: question)
            if let answer {
                Divider().overlay(accent.opacity(0.14))
                exchangeBody(label: unavailable ? "Supervisor unavailable" : "Answer", text: answer)
            } else {
                Text("Waiting for the supervisor’s answer…")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }

        case .repliedToWorker(
            let workerID, let question, let answer, let delivered, let message,
            let grantedScope):
            workerRow(workerID: workerID, fallbackTask: question?.task ?? "Subagent")
            if let question {
                Divider().overlay(accent.opacity(0.14))
                exchangeBody(label: "Question", text: question.body)
            }
            Divider().overlay(accent.opacity(0.14))
            exchangeBody(label: delivered ? "Answer" : "Reply not delivered", text: answer)
            if !grantedScope.isEmpty {
                Divider().overlay(accent.opacity(0.14))
                exchangeBody(
                    label: "Write scope now", text: grantedScope.joined(separator: "\n"),
                    // Paths, not prose: `_` in a filename is not emphasis.
                    markdown: false)
            }
            if let message {
                Divider().overlay(accent.opacity(0.14))
                exchangeBody(label: "Details", text: message, danger: true)
            }

        case .supervised(let events, let remainingRunning):
            if events.isEmpty {
                Text(remainingRunning == 0 ? "All subagents have reported." : "No new subagent updates.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            } else {
                ForEach(Array(events.enumerated()), id: \.offset) { index, event in
                    if index > 0 { Divider().overlay(accent.opacity(0.14)) }
                    OrchestraEventRow(
                        event: event, accent: accent,
                        workerRow: { AnyView(workerRow(workerID: $0, fallbackTask: $1)) })
                }
            }
        }
    }

    /// The worker title is a button in the supervisor/main chat. A summary can be absent briefly
    /// during spawn/replay, in which case retain a readable, non-interactive fallback rather than
    /// exposing the raw session identifier as the primary label.
    @ViewBuilder
    private func workerRow(workerID: SessionID, fallbackTask: String) -> some View {
        if let summary = store.summaries.first(where: { $0.id == workerID }) {
            Button { store.openSession(summary) } label: {
                Label(summary.title, systemImage: "person.crop.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open this subagent’s session")
            .padding(.horizontal, 12)
        } else {
            Label(fallbackTask, systemImage: "person.crop.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
        }
    }

    private func exchangeBody(
        label: String, text: String, danger: Bool = false, compact: Bool = false,
        markdown: Bool = true
    ) -> some View {
        // Bounded like a tool result body: a worker report can be enormous, and an uncapped Text
        // would stall the visible segment the moment the card is expanded.
        let (shown, elided) = TranscriptRow.cappedOutput(text)
        return VStack(alignment: .leading, spacing: 3) {
            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(
                    danger ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
            // Both sides of a supervisor exchange are agent prose, so render them as Markdown.
            // `bodySize` reproduces the `.body`/`.callout` sizes this used before.
            if markdown {
                MarkdownText(
                    markdown: shown,
                    bodySize: compact ? 12 : 13,
                    textColor: danger ? palette.danger : nil)
                    .textSelection(.enabled)
            } else {
                Text(shown)
                    .font(compact ? .callout : .body)
                    .foregroundStyle(
                        danger ? AnyShapeStyle(palette.danger) : AnyShapeStyle(AppTheme.primaryText))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if elided > 0 { TruncatedOutputNote(elided: elided) }
        }
        .padding(.horizontal, 12).padding(.vertical, compact ? 0 : 10)
    }
}

/// One event within a "Worker updates" card — a worker's question, report, or failure. A
/// supervised wave can carry a dozen of these, each a paragraph long, so like the enclosing card
/// this collapses to a single header line (worker + one-line preview) and reveals the full body
/// only on tap.
private struct OrchestraEventRow: View {
    @Environment(\.appPalette) private var palette
    let event: ToolCardPresentation.OrchestraExchange.Event
    let accent: Color
    let workerRow: (SessionID, String) -> AnyView

    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                workerRow(event.workerID, event.task)
                Spacer(minLength: 6)
                Text(eventLabel.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(
                        event.kind == .failed ? AnyShapeStyle(palette.danger) : AnyShapeStyle(.secondary))
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.trailing, 12)
            .contentShape(Rectangle())
            .onTapGesture {
                expanded.toggle()  // un-animated: see ToolCallRow's tap handler
            }
            if expanded {
                exchangeBody
            } else if let preview = OrchestraExchangeCard.oneLine(event.body) {
                Text(MarkdownText.previewAttributed(preview))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 12)
            }
        }
        .padding(.vertical, 9)
    }

    private var eventLabel: String { OrchestraExchangeCard.eventLabel(event.kind) }

    private var exchangeBody: some View {
        // Bounded like a tool result body: a worker report can be enormous, and an uncapped Text
        // would stall the visible segment the moment the row is expanded.
        let (shown, elided) = TranscriptRow.cappedOutput(event.body)
        return VStack(alignment: .leading, spacing: 3) {
            // A worker's question or report is agent prose — same Markdown treatment the
            // transcript gives a response, at the `.callout` size this row used.
            MarkdownText(
                markdown: shown,
                bodySize: 12,
                textColor: event.kind == .failed ? palette.danger : nil)
                .textSelection(.enabled)
            if elided > 0 { TruncatedOutputNote(elided: elided) }
        }
        .padding(.horizontal, 12)
    }
}

/// One line in a tool-call block's collapsed headline: a finished line — the deterministic
/// merge for a non-summarized family, or the model's rewrite once it lands — or a placeholder
/// shown while a summarized family's AI line is still being generated, so the heuristic never
/// flashes in for a call that's about to be rewritten.
private enum SummaryLine: Equatable {
    case ready(String)
    case pending(verb: String)
}

/// A run of consecutive tool calls rendered as ONE contiguous rounded card. Same-tool
/// calls are always folded into one line ("Read a, b from dir/"), whatever the AI toggle;
/// with "Summarize tool calls with AI" on, eligible lines are rephrased by the on-device
/// model once they land. Each line carries a glyph for its tool and sits on its own row
/// so the block reads cleanly. A long block shows the first five lines with a "See more";
/// tapping the block (or "See more") reveals every individual call, each with its output.
private struct ToolGroupRow: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    @Environment(\.transcriptInSubagent) private var inSubagent
    @Environment(\.lockLinesByToolCall) private var lockLinesByToolCall
    @AppStorage(TranscriptDisplay.summarizeToolCallsKey) private var summarizeToolCalls = true
    @AppStorage(TranscriptDisplay.showLockEventsKey) private var showLockEvents = true
    @AppStorage(TranscriptDisplay.toolSummaryScopeKey)
    private var toolSummaryScopeRaw = ToolSummaryScope.bashOnly.rawValue
    let signature: Int
    let calls: [(call: ToolCall, result: ToolResult?, finished: Bool)]
    var presentation: ToolGroupPresentation? = nil
    var toolPresentations: [String: ToolCardPresentation] = [:]
    @State private var blockExpanded = false

    /// Expanded per-call rows reveal in bounded batches, exactly like
    /// `SubagentActivityStream.stepBatch`: this card's expanded children lay out eagerly, and
    /// `coalesceToolRuns` puts no upper bound on a run's length — a subagent's long tool
    /// loop arrives here as ONE group (bypassing the stream's per-child batching), and a
    /// single tap that laid out hundreds of rows at once stalled the main thread and froze
    /// the app. First `rowBatch` on expand, then `rowBatch` more per tap.
    private static let rowBatch = 40
    @State private var shownRows = Self.rowBatch

    /// Which families the AI rewrites — mirrors the store's scope so the view knows which
    /// lines are summarized (and thus shown as a loading placeholder until their AI line
    /// lands) versus a plain deterministic merge shown straight away.
    private var scope: ToolSummaryScope { ToolSummaryScope(rawValue: toolSummaryScopeRaw) ?? .bashOnly }

    /// A collapsed block shows at most this many summary lines before a "See more".
    private static let collapsedLineLimit = 5

    private var allFinished: Bool {
        presentation?.allFinished ?? calls.allSatisfy(\.finished)
    }
    private var worktreeRoot: String? { store.openTranscriptWorktreeRoot }

    /// The block's headline lines. With AI off, the deterministic heuristic merge of the
    /// whole run (read-then-edit folds included). With AI on, one entry per tool family in
    /// run order: a non-summarized family (Read, or anything outside the scope) shows its
    /// plain merge straight away, while a summarized family (Bash always; others under the
    /// "all" scope) shows its model line once it lands — and a loading placeholder until
    /// then, so the heuristic never flashes in for a call that's about to be rewritten.
    private var displayLines: [SummaryLine] {
        if let presentation {
            guard summarizeToolCalls, !inSubagent else {
                return presentation.plainLines.map(SummaryLine.ready)
            }
            return presentation.families.map { family in
                guard family.aiEligible(scope: scope) else {
                    return .ready(family.fallbackLine)
                }
                if family.isBash {
                    if let id = family.firstToolCallID, let line = store.bashBlockLine(id) {
                        return .ready(line)
                    }
                    return .pending(verb: family.verb)
                }
                if let lines = store.toolFamilyLines(family.signature), let line = lines.first {
                    return .ready(line)
                }
                return .pending(verb: family.verb)
            }
        }
        let rawCalls = calls.map(\.call)
        // Off, or nested inside a subagent (whose inner calls are never AFM-summarized): show
        // the deterministic heuristic merge straight away, with no pending placeholders.
        guard summarizeToolCalls, !inSubagent else {
            return HeuristicSummary.toolGroupLines(rawCalls, relativeTo: worktreeRoot).map { .ready($0) }
        }
        var out: [SummaryLine] = []
        for family in HeuristicSummary.families(rawCalls) {
            if !family.aiEligible(scope: scope) {
                out.append(.ready(HeuristicSummary.line(for: family, relativeTo: worktreeRoot)))
            } else if family.isBash {
                // Bash's live line is keyed by the block's stable id (its first call's id).
                if let first = family.calls.first, let line = store.bashBlockLine(first.toolCallID) {
                    out.append(.ready(line))
                } else {
                    out.append(.pending(verb: family.verb))
                }
            } else {
                let familySignature = TranscriptProjection.toolGroupSignature(family.calls)
                if let lines = store.toolFamilyLines(familySignature), !lines.isEmpty {
                    out.append(contentsOf: lines.map { SummaryLine.ready($0) })
                } else {
                    out.append(.pending(verb: family.verb))
                }
            }
        }
        return out
    }

    /// When the block *leads* with a sub-agent spawn (`Task`/`Agent`), the short
    /// `description` the parent gave it. Surfaced as an emphasized headline so a
    /// collapsed agent block says what the subagent was sent to do rather than a
    /// generic "Ran a subagent".
    private var agentPurpose: String? {
        if let prepared = presentation?.agentPurpose { return prepared }
        guard let first = calls.first?.call, first.name == "Task" || first.name == "Agent"
        else { return nil }
        let purpose = (first.input["description"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return purpose.isEmpty ? nil : purpose
    }

    /// Summary lines beneath the headline. When an agent-purpose headline is shown it
    /// replaces the generic sub-agent line, so drop that from the body to avoid a
    /// redundant "Ran a subagent" right under the purpose.
    private var bodyLines: [SummaryLine] {
        guard agentPurpose != nil else { return displayLines }
        return displayLines.filter { line in
            if case .ready(let text) = line, text == HeuristicSummary.subagentVerb { return false }
            return true
        }
    }

    /// Lines actually shown: capped to the collapsed limit either way. Collapsed, the
    /// remainder is reached via "See more" (which expands the block); expanded, the
    /// per-call rows below carry the full detail — so a giant run's headline never lays
    /// out hundreds of summary lines on top of its (batched) call rows.
    private var displayedLines: [SummaryLine] {
        let lines = bodyLines
        guard lines.count > Self.collapsedLineLimit else { return lines }
        return Array(lines.prefix(Self.collapsedLineLimit))
    }

    private var hiddenLineCount: Int {
        guard let presentation else {
            return max(0, bodyLines.count - Self.collapsedLineLimit)
        }
        let total = summarizeToolCalls && !inSubagent
            ? presentation.familyCount : presentation.plainLineCount
        let removedAgentLine = agentPurpose == nil ? 0 : 1
        return max(0, total - removedAgentLine - displayedLines.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture {
                    // Un-animated: see ToolCallRow's tap handler for the rationale.
                    blockExpanded.toggle()
                }
            if blockExpanded {
                let visible = min(shownRows, calls.count)
                ForEach(Array(calls.prefix(visible).enumerated()), id: \.element.call.toolCallID) { _, entry in
                    Divider().overlay(palette.accent.opacity(0.14))
                    ToolCallRow(call: entry.call, result: entry.result,
                                finished: entry.finished,
                                presentation: toolPresentations[entry.call.toolCallID],
                                worktreeRoot: worktreeRoot, inGroup: true)
                }
                if visible < calls.count {
                    Divider().overlay(palette.accent.opacity(0.14))
                    revealMoreRows(remaining: calls.count - visible)
                }
                // A footer collapse control so a long, scrolled-through block can be folded
                // back without hunting for the header at the top.
                Divider().overlay(palette.accent.opacity(0.14))
                collapseFooter
            }
        }
        .background(palette.accent.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.accent.opacity(0.14), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            // A block led by a sub-agent reads as "Agent: <purpose>", emphasized and a
            // touch larger than the activity lines, even collapsed.
            if let agentPurpose {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: TranscriptRow.toolIcon(calls[0].call.name))
                        .font(.body)
                        .foregroundStyle(palette.accent)
                        .frame(width: 18)
                    Text("Agent: \(agentPurpose)")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryText)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    trailingControls
                }
            }
            ForEach(Array(displayedLines.enumerated()), id: \.offset) { index, line in
                summaryLineRow(line, index: index)
            }
            if !blockExpanded, hiddenLineCount > 0 { seeMore }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        // Cross-fade the headline when the heuristic lines are replaced by the AFM summary.
        .animation(.easeInOut(duration: 0.2), value: displayedLines)
    }

    /// One headline row: a finished line (glyph + prose) or, for a summarized family whose
    /// AI line hasn't landed yet, a subtle loading placeholder (glyph + shimmer bar + spinner)
    /// so the heuristic never flashes in first. The count + chevron pin to the first row.
    @ViewBuilder
    private func summaryLineRow(_ line: SummaryLine, index: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            switch line {
            case .ready(let text):
                Image(systemName: Self.icon(for: text))
                    .font(.caption)
                    .foregroundStyle(palette.accent)
                    .frame(width: 16)
                Text(Self.styledLine(text))
                    .font(.callout)
                    .foregroundStyle(AppTheme.primaryText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
            case .pending(let verb):
                Image(systemName: Self.icon(for: verb))
                    .font(.caption)
                    .foregroundStyle(palette.accent)
                    .frame(width: 16)
                pendingPlaceholder
            }
            Spacer(minLength: 6)
            // Pin the count + chevron to the headline: the purpose row carries them
            // when present, otherwise the first summary line does.
            if agentPurpose == nil, index == 0 { trailingControls }
        }
    }

    /// The loading stand-in for a summarized line whose AI text is still being generated:
    /// a muted bar (where the prose will land) plus a small spinner.
    private var pendingPlaceholder: some View {
        HStack(spacing: 7) {
            // Anchor the bar to a hidden line of the prose it stands in for: an empty
            // `.callout` glyph gives the placeholder the exact line height, leading, and
            // baseline of the real text, so the transcript doesn't jump vertically (or
            // re-align against the baseline) when the AI line replaces it. The visible bar
            // stays 10pt tall, centered in that text-sized box.
            Text(verbatim: " ")
                .font(.callout)
                .frame(width: 150)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.tertiary)
                        .frame(height: 10)
                        .opacity(0.45)
                )
            ProgressView().controlSize(.small).scaleEffect(0.6)
        }
    }

    /// The lock state of any call in the block that is currently waiting/held (newest wins), so a
    /// collapsed block can flag at a glance that it holds a file lock. `nil` when nothing is locked,
    /// every lock has been released, or the "Show lock events" setting is off — expand to see which
    /// calls and paths (each per-call row carries its own lock line).
    private var blockLockState: NoteLock.State? {
        guard showLockEvents else { return nil }
        if let prepared = presentation?.activeLockState { return prepared }
        for entry in calls.reversed() {
            if let state = lockLinesByToolCall[entry.call.toolCallID]?.last?.state, state != .released {
                return state
            }
        }
        return nil
    }

    private var trailingControls: some View {
        HStack(spacing: 6) {
            // A held/waiting lock anywhere in the block shows as a small glyph, collapsed.
            if let lockState = blockLockState {
                Image(systemName: LockLineStyle.icon(lockState))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            // The call count makes the block's collapsed scope obvious at a glance.
            Text("\(calls.count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
            if !allFinished {
                ProgressView().controlSize(.small).scaleEffect(0.7)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(blockExpanded ? 90 : 0))
        }
    }

    private var collapseFooter: some View {
        Button {
            blockExpanded = false  // un-animated: see ToolCallRow's tap handler
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.up")
                    .font(.caption2.weight(.semibold))
                Text("Collapse")
                    .font(.caption.weight(.medium))
                Spacer(minLength: 0)
            }
            .foregroundStyle(palette.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    private var seeMore: some View {
        Button {
            blockExpanded = true  // un-animated: see ToolCallRow's tap handler
        } label: {
            Text("See \(hiddenLineCount) more…")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.accent)
        }
        .buttonStyle(.plain)
        .padding(.leading, 25)  // align with the text column, past the icon gutter
    }

    /// The "Show N more calls" reveal at the tail of a truncated expanded block — each tap
    /// lays out one more bounded batch (mirrors `SubagentActivityStream.revealMore`), keeping
    /// every call reachable without a single unbounded render.
    private func revealMoreRows(remaining: Int) -> some View {
        let next = min(Self.rowBatch, remaining)
        return Button {
            shownRows += Self.rowBatch  // un-animated: see ToolCallRow's tap handler
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.down")
                Text("Show \(next) more call\(next == 1 ? "" : "s")")
                Text("· \(remaining) remaining").foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A merged headline as styled text. For a file-family line (Read/Edited/Wrote …) the
    /// path portion is set in the same monospaced, secondary style the per-call rows give
    /// "Read <path>", so the path stands apart from the verb at a glance. Lines without a
    /// file path — Ran/Searched/Fetched and any AI-rewritten prose — render plain.
    ///
    /// Only the filenames, paths, and directories themselves take the monospaced run; the
    /// connective punctuation the merge inserts between them — the commas, the "; " between
    /// directory groups, the " from " before a shared directory, and the terminating period
    /// — stays in the row's regular prose font so it doesn't read as part of a filename.
    private static func styledLine(_ line: String) -> AttributedString {
        guard let (verb, path) = HeuristicSummary.filePathBody(of: line) else {
            // Ran/Searched/Fetched and any model-rewritten prose: no path to set apart, but the
            // line may carry `code` spans (a command, flag, or symbol) — render them as Markdown.
            return TranscriptRow.inlineMarkdown(HeuristicSummary.terminated(line))
        }
        var result = AttributedString(verb + " ")
        result.append(styledPathBody(path))
        // The terminating period rides outside the monospaced run, as plain punctuation.
        if let last = path.last, !".!?…".contains(last) {
            result.append(AttributedString("."))
        }
        return result
    }

    /// Styles a merged file-path body so only the paths render monospaced/secondary while
    /// the connective tissue the merge inserts stays in the regular prose font: groups are
    /// joined by "; ", filenames within a group by ", ", a shared directory is introduced by
    /// " from ", and an overflow count trails as " +N more". See `mergeFilePaths`.
    private static func styledPathBody(_ body: String) -> AttributedString {
        // Peel off a trailing "+N more" overflow tag — it's a count, not a path.
        var core = body
        var overflow = ""
        if let range = core.range(of: #" \+\d+ more$"#, options: .regularExpression) {
            overflow = String(core[range])
            core = String(core[..<range.lowerBound])
        }
        var result = AttributedString()
        for (groupIndex, group) in core.components(separatedBy: "; ").enumerated() {
            if groupIndex > 0 { result.append(AttributedString("; ")) }
            for (itemIndex, item) in group.components(separatedBy: ", ").enumerated() {
                if itemIndex > 0 { result.append(AttributedString(", ")) }
                // The last filename of a multi-file group may carry a " from dir/" tail;
                // monospace the filename and the directory, but not the " from " between.
                if let from = item.range(of: " from ") {
                    result.append(monospacedPath(String(item[..<from.lowerBound])))
                    result.append(AttributedString(" from "))
                    result.append(monospacedPath(String(item[from.upperBound...])))
                } else {
                    result.append(monospacedPath(item))
                }
            }
        }
        if !overflow.isEmpty { result.append(AttributedString(overflow)) }
        return result
    }

    /// A path token in the monospaced, secondary style the per-call rows use for "Read <path>".
    private static func monospacedPath(_ path: String) -> AttributedString {
        var run = AttributedString(path)
        run.font = .system(.caption, design: .monospaced)
        run.foregroundColor = .secondary
        return run
    }

    /// A per-line glyph from the line's leading verb (Read / Edited / Ran / Searched …),
    /// so each merged line is identifiable at a glance. Works for heuristic and AI lines
    /// alike — the model is told to lead with the same verbs.
    private static func icon(for line: String) -> String {
        // A combined "Read, Edited …" / "Read, Wrote …" line is a modification at heart —
        // show the edit glyph rather than the leading Read's.
        if line.hasPrefix("Read, ") { return "pencil" }
        let verb = line.split(separator: " ").first.map { $0.lowercased() } ?? ""
        switch verb {
        case "read": return "doc.text"
        case "edited", "wrote", "created": return "pencil"
        case "ran": return "terminal"
        case "searched", "listed", "grepped", "found": return "magnifyingglass"
        case "fetched": return "globe"
        default: return "square.stack.3d.up"
        }
    }
}

/// Extra vertical breathing room around non-response rows (tool calls, thinking,
/// and pass-through events). It sets these apart from the agent's actual prose,
/// which renders tight, so real responses are visually obvious in the transcript.
private struct NonResponsePadding: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.vertical, 8)
    }
}

// MARK: - Delegation & multi-agent cards
//
// Two things land here: Claude Code's own subagents, spawned through the `Task` tool, and
// Nucleic's managed workers, spawned through `nucleic_worker`. Both are delegated work, so
// both get the orchestra gold that sets them apart from the agent's own tool calls: a lone
// spawn becomes a `SubagentCard` (which names itself Worker or Subagent accordingly), and a
// parallel wave becomes an `OrchestrationCard`. Both build entirely from the existing
// tool-call/result events (`ToolCall.parentToolCallID` already links a subagent's inner calls
// to its parent), so no protocol or projection changes are needed.

/// The lifecycle state of a spawned agent (defined in `WorkerStatus.swift`, which the
/// panel and the composer's working bar share), read from its tool result: no result
/// yet → still working; an error result → failed; otherwise → done. This initializer stays
/// here because it reads the envelope shapes `Subagent` knows about, which are this file's.
extension WorkerRunState {
    init(result: ToolResult?) {
        guard let result else { self = .running; return }
        // A `Task` subagent surfaces failure as an error result. A `nucleic_worker` worker
        // instead returns a *non-error* result whose JSON envelope carries `{"ok": false}` (or
        // `{"denied": true}`) in-band, so read that too — otherwise a failed worker would read
        // as "Done".
        self = (result.isError || Subagent.workerFailed(result)) ? .failed : .done
    }
}

/// Pulls the human-facing bits out of a `Task` tool call so the subagent cards agree on what
/// to show.
private enum Subagent {
    /// The subagent flavor (`subagent_type`: "Explore", "general-purpose", …), or nil.
    static func type(_ call: ToolCall) -> String? {
        let raw = call.input["subagent_type"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// The one-line task the parent handed the subagent: a `nucleic_worker` worker's `task`
    /// label, or a `Task` subagent's `description`, falling back to the full `prompt`, then a
    /// generic label.
    static func taskLabel(_ call: ToolCall) -> String {
        if let task = call.input["task"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
            return task
        }
        if let description = call.input["description"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
            return description
        }
        if let prompt = call.input["prompt"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            return prompt
        }
        return "Subagent task"
    }

    /// "Explore — find the composer", joining the flavor and task for a compact one-liner.
    static func headline(_ call: ToolCall) -> String {
        let label = taskLabel(call)
        if let type = type(call) { return "\(type) — \(label)" }
        return label
    }

    /// The subagent's returned report, or nil while it's still working / reported nothing.
    /// Materializes the full report string — gate on `hasReport` and only call this on the
    /// expanded path (the collapsed card just needs to know whether a report exists).
    static func report(_ result: ToolResult?) -> String? {
        guard let result else { return nil }
        let text = TranscriptRow.resultText(result.content)
        // A `nucleic_worker` worker returns a JSON envelope, not prose — surface the worker's
        // actual `output` (or its failure `message`) rather than the raw `{ok,session_id,…}`
        // blob. A `Task` subagent returns prose, which stays untouched. Both keep the
        // `hasReport ⇔ report != nil` invariant: whenever the result has text, this is non-nil.
        if let worker = workerText(text), !worker.isEmpty { return worker }
        return text.isEmpty ? nil : text
    }

    /// Whether `report(result)` would be non-nil, without building the string — the
    /// collapsed cards evaluate expandability on every render (every agent row of a
    /// fan-out, on every streaming update), so it must stay O(1) in the report's size.
    static func hasReport(_ result: ToolResult?) -> Bool {
        guard let result else { return false }
        return TranscriptRow.resultHasText(result.content)
    }

    /// Whether a `nucleic_worker` worker result reports failure — a `{"ok": false}` completion
    /// or a `{"denied": true}` refusal, both delivered as non-error tool results. False for any
    /// other tool (a `Task` subagent, whose failure is an error result handled separately).
    static func workerFailed(_ result: ToolResult) -> Bool {
        guard let envelope = workerEnvelope(TranscriptRow.resultText(result.content)) else {
            return false
        }
        if let denied = envelope["denied"] as? Bool, denied { return true }
        if let ok = envelope["ok"] as? Bool { return !ok }
        return false
    }

    /// The human-facing text of a `nucleic_worker` worker envelope — the worker's `output` on
    /// success, or its `message` on failure/denial — or nil when `text` isn't such an envelope
    /// (so a `Task` subagent's prose report falls through unchanged).
    private static func workerText(_ text: String) -> String? {
        guard let envelope = workerEnvelope(text) else { return nil }
        if let denied = envelope["denied"] as? Bool, denied {
            return envelope["message"] as? String ?? ""
        }
        guard let ok = envelope["ok"] as? Bool else { return nil }
        return ok ? (envelope["output"] as? String ?? "")
                  : (envelope["message"] as? String ?? "")
    }

    /// Parses a `nucleic_worker` result string into its JSON envelope, gated on the envelope's
    /// signature keys (`ok` / `denied`) so an arbitrary JSON-shaped tool result isn't mistaken
    /// for one. Nil for anything that isn't a worker envelope.
    private static func workerEnvelope(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["ok"] != nil || object["denied"] != nil
        else { return nil }
        return object
    }
}

/// One worker dispatched by a `nucleic_delegate_plan` call, read out of the plan's result envelope.
///
/// A plan spawns its workers as their own Nucleic sessions and returns only their ids — unlike a
/// `Task` subagent, nothing about how a worker *fares* comes back through this tool call (results
/// reach the supervisor later, through `nucleic_supervise`). So the card resolves each worker's live
/// state from the store by session id; `sessionID` is what makes that lookup possible.
private typealias PlanWorker = ToolCardPresentation.PlanWorker

/// One batch of a dispatched plan: its name, what it was for, and the workers it spawned. `rejected`
/// carries tasks Nucleic could not spawn, so a partially-dispatched plan doesn't read as complete.
private typealias PlanBatch = ToolCardPresentation.PlanBatch

/// Reads the `nucleic_delegate_plan` call + result into the batches the card renders.
private enum DelegatedPlan {
    static func isPlanCall(_ call: ToolCall) -> Bool {
        call.name == MCPApprovalServer.qualifiedOrchestraPlanToolName
    }

    /// The orchestrator's prose plan, from the call's input.
    static func planText(_ call: ToolCall) -> String? {
        let raw = call.input["plan"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Each batch's stated purpose, keyed by batch name — it lives in the *call* (what was asked for),
    /// while the workers live in the *result* (what was actually spawned).
    static func purposes(_ call: ToolCall) -> [String: String] {
        var out: [String: String] = [:]
        for batch in (call.input["batches"]?.arrayValue ?? [])
            + (call.input["sequences"]?.arrayValue ?? [])
        {
            guard let name = batch["name"]?.stringValue,
                let purpose = batch["purpose"]?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                !purpose.isEmpty
            else { continue }
            out[name] = purpose
        }
        return out
    }

    /// The dispatched batches, or nil while the call is still in flight / the result isn't a plan
    /// ack. Nil is also what a `{denied:true}` refusal yields — see ``denial(_:)``.
    static func batches(call: ToolCall, result: ToolResult?) -> [PlanBatch]? {
        guard let result, let envelope = envelope(result) else { return nil }
        guard let rawBatches = envelope["batches"] as? [[String: Any]] else { return nil }
        let purposes = purposes(call)
        let batches = rawBatches.compactMap { raw -> PlanBatch? in
            guard let name = raw["batch"] as? String else { return nil }
            let workers = (raw["workers"] as? [[String: Any]] ?? []).compactMap {
                worker -> PlanWorker? in
                guard let id = worker["worker_id"] as? String, !id.isEmpty else { return nil }
                let task = (worker["task"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return PlanWorker(
                    sessionID: SessionID(rawValue: id), task: task ?? "Delegated task")
            }
            let rejected = (raw["rejected"] as? [[String: Any]] ?? []).compactMap {
                $0["task"] as? String
            }
            guard !workers.isEmpty || !rejected.isEmpty else { return nil }
            return PlanBatch(
                name: name, purpose: purposes[name], workers: workers, rejected: rejected)
        }
        return batches.isEmpty ? nil : batches
    }

    /// The refusal message when the plan was denied outright (no worker spawned), else nil.
    static func denial(_ result: ToolResult?) -> String? {
        guard let result, let envelope = envelope(result) else { return nil }
        if let denied = envelope["denied"] as? Bool, denied {
            return envelope["message"] as? String ?? "The plan was not dispatched."
        }
        return nil
    }

    private static func envelope(_ result: ToolResult) -> [String: Any]? {
        let text = TranscriptRow.resultText(result.content)
        guard let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            object["ok"] != nil || object["denied"] != nil
        else { return nil }
        return object
    }
}

// `WorkerStatusGlyph` and `WorkerStatusChip` live in `WorkerStatus.swift` — the panel and
// the composer's working bar show the same spinner/check/cross for the same worker.

/// One delegated agent, as a gold card: its type and the task it was given, a live
/// Working / Done / Failed status, and — once it reports back — its findings, collapsed by
/// default. Mirrors the other transcript cards (GitBlockCard et al.) in the orchestra hue.
///
/// Renders both flavors of delegation, and says which: a Nucleic-managed **Worker** (spawned
/// through `nucleic_worker`, with a session of its own to open) or the provider's own
/// in-transcript **Subagent** (a `Task`/`Agent` call, which has none). Only the header word
/// differs — the shape of the thing being reported is identical.
private struct SubagentCard: View {
    @Environment(\.appPalette) private var palette
    let call: ToolCall
    let result: ToolResult?
    let finished: Bool
    /// The subagent's own activity — its inner Read/Bash/Edit/thinking/prose — nested here so
    /// the card can show what it actually did, on expand.
    let children: [TranscriptItem]
    var presentation: ToolCardPresentation.Subagent? = nil
    var payload: ToolPayloadReference? = nil
    @State private var expanded = false

    private let accent = AppTheme.orchestra
    private var state: WorkerRunState {
        guard result != nil else { return .running }
        if let presentation { return presentation.failed ? .failed : .done }
        return WorkerRunState(result: result)
    }
    private var report: String? { Subagent.report(result) }
    /// Expandable once there's something to reveal: a captured activity stream, or (for a
    /// replayed/legacy transcript with none) the subagent's returned report. Uses the O(1)
    /// `hasReport` probe — this runs on every render, and `report` builds the whole string.
    private var hasDetail: Bool {
        !children.isEmpty || payload != nil || Subagent.hasReport(result)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture {
                    guard hasDetail else { return }
                    expanded.toggle()  // un-animated: see ToolCallRow's tap handler
                }
            if expanded, hasDetail {
                Divider().overlay(accent.opacity(0.2))
                SubagentActivityStream(
                    children: children,
                    fallbackReport: payload == nil ? report : nil,
                    fallbackPayload: payload)
            }
        }
        .background(accent.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.22), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "person.2.fill")
                    .font(.body)
                    .foregroundStyle(accent)
                    .frame(width: 18)
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("Subagent")
                    if let type = presentation?.type ?? Subagent.type(call) {
                        Text(" · \(type)").foregroundStyle(.secondary)
                    }
                }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryText)
                Spacer(minLength: 6)
                WorkerStatusChip(state: state)
                if hasDetail {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text(presentation?.task ?? Subagent.taskLabel(call))
                .font(.callout)
                .foregroundStyle(AppTheme.primaryText)
                .lineLimit(expanded ? nil : 2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

/// A subagent's nested activity — the calls, thinking, and prose it produced — rendered with
/// the same row views the main transcript uses, but flagged `transcriptInSubagent` so inner
/// tool lines stay literal (the AFM summaries are only computed for the top-level conversation,
/// so a nested Bash line shows its command straight away rather than a spinner that never
/// resolves). Nested subagents recurse into their own cards.
private struct SubagentActivityStream: View {
    let children: [TranscriptItem]
    /// Shown when there's no captured inner activity (a replayed/legacy transcript, or an agent
    /// that hasn't streamed anything yet) but the subagent returned a final report.
    var fallbackReport: String? = nil
    /// Preferred lazy report path for projection-backed cards.
    var fallbackPayload: ToolPayloadReference? = nil

    /// Replacing pages rather than accumulating every reveal keeps the nested hierarchy bounded
    /// while its parent native-list row remains mounted.
    @State private var pageIndex = 0

    var body: some View {
        if !children.isEmpty {
            let page = TranscriptNestedActivityPage.resolve(
                index: pageIndex, itemCount: children.count)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(children[page.range]) { child in
                    TranscriptRow(item: child)
                }
                if page.count > 1 {
                    pageControls(page)
                }
            }
            .environment(\.transcriptInSubagent, true)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let fallbackPayload {
            AsyncToolOutput(payload: fallbackPayload, mode: .workerReport)
                .padding(.horizontal, 12).padding(.vertical, 10)
        } else if let fallbackReport {
            // Bounded like a tool result body: a subagent can return a huge report, and an
            // uncapped Text would stall its visible segment when revealed.
            let (shown, elided) = TranscriptRow.cappedOutput(fallbackReport)
            VStack(alignment: .leading, spacing: 6) {
                // A report is agent prose: render its headings, lists, links and code the way
                // the transcript renders a response, at the `.callout` size this row used.
                MarkdownText(markdown: shown, bodySize: 12)
                    .textSelection(.enabled)
                if elided > 0 { TruncatedOutputNote(elided: elided) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
    }

    private func pageControls(_ page: TranscriptNestedActivityPage) -> some View {
        HStack(spacing: 10) {
            Button {
                pageIndex = max(0, page.index - 1)
            } label: {
                Label("Previous", systemImage: "chevron.up")
            }
            .disabled(page.index == 0)
            Spacer(minLength: 0)
            Text("Steps \(page.range.lowerBound + 1)–\(page.range.upperBound) of \(children.count)")
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button {
                pageIndex = min(page.count - 1, page.index + 1)
            } label: {
                Label("Next", systemImage: "chevron.down")
            }
            .disabled(page.index + 1 >= page.count)
        }
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.medium))
        .foregroundStyle(AppTheme.orchestra)
        .buttonStyle(.plain)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A multi-agent fan-out: a wave of two or more agents spawned together, the visual
/// centerpiece of orchestra's orchestration. The header sums up the wave (count + overall
/// status); each agent is its own row — a one-line status that expands independently to
/// reveal that agent's live activity stream and report. Gold throughout to mark it as
/// orchestration work.
///
/// Like `SubagentCard`, the wave names what it holds: Workers when every call is a
/// Nucleic-managed spawn, Subagents otherwise (a provider-native `Task` wave, or a mix — a
/// mixed wave takes the broader word rather than claiming sessions half of it doesn't have).
private struct OrchestrationCard: View {
    @Environment(\.appPalette) private var palette
    let calls: [ToolEntry]
    let presentations: [String: ToolCardPresentation]
    var presentation: ToolGroupPresentation? = nil
    var onOpenWorkers: (() -> Void)?

    private let accent = AppTheme.orchestra
    /// Match delegated-plan cards: the transcript shows a bounded worker summary and the
    /// Workers panel owns the complete fan-out.
    private static let inlineLimit = 8

    /// Overall wave status: failed if any subagent failed, else running if any is still
    /// working, else done.
    private var overall: WorkerRunState {
        if let presentation {
            if presentation.failed { return .failed }
            return presentation.completedCount < presentation.callCount ? .running : .done
        }
        let states = calls.map { entry -> WorkerRunState in
            guard entry.result != nil else { return .running }
            if let prepared = presentations[entry.call.toolCallID]?.subagent {
                return prepared.failed ? .failed : .done
            }
            return WorkerRunState(result: entry.result)
        }
        if states.contains(where: { if case .failed = $0 { true } else { false } }) { return .failed }
        if states.contains(where: { if case .running = $0 { true } else { false } }) { return .running }
        return .done
    }

    private var doneCount: Int {
        presentation?.completedCount ?? calls.filter { $0.result != nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ForEach(Array(calls.prefix(Self.inlineLimit).enumerated()),
                    id: \.element.call.toolCallID) { _, entry in
                Divider().overlay(accent.opacity(0.18))
                OrchestrationAgentRow(
                    entry: entry,
                    presentation: presentations[entry.call.toolCallID]?.subagent,
                    payload: presentations[entry.call.toolCallID]?.payload)
            }
            if calls.count > Self.inlineLimit {
                Divider().overlay(accent.opacity(0.18))
                overflowRow(hidden: calls.count - Self.inlineLimit)
            }
        }
        .background(accent.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.22), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "rectangle.3.group.fill")
                .font(.body)
                .foregroundStyle(accent)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text("Multiple Subagents")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryText)
                Text("\(calls.count) subagents · \(doneCount) done")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            WorkerStatusChip(state: overall)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private func overflowRow(hidden: Int) -> some View {
        Group {
            if let onOpenWorkers {
                Button(action: onOpenWorkers) {
                    HStack(spacing: 6) {
                        Image(systemName: "person.2.fill")
                        Text("View \(hidden) more in Subagents panel")
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption2)
                    }
                    .contentShape(Rectangle())
                }
            } else {
                Label("\(hidden) more subagents", systemImage: "person.2.fill")
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(accent)
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// One agent within a fan-out: a one-line status header (glyph + "Type — task") that
/// expands on tap to reveal that agent's own activity stream — the Read/Bash/Edit/thinking it
/// produced — and, failing that, its returned report. Each row tracks its own expansion so
/// agents open independently.
private struct OrchestrationAgentRow: View {
    let entry: ToolEntry
    var presentation: ToolCardPresentation.Subagent? = nil
    var payload: ToolPayloadReference? = nil
    @State private var expanded = false

    private let accent = AppTheme.orchestra
    private var state: WorkerRunState {
        guard entry.result != nil else { return .running }
        if let presentation { return presentation.failed ? .failed : .done }
        return WorkerRunState(result: entry.result)
    }
    private var report: String? { Subagent.report(entry.result) }
    /// O(1) probe (see `SubagentCard.hasDetail`): every agent row of a fan-out evaluates
    /// this on every streaming update, so it must not materialize the report string.
    private var hasDetail: Bool {
        !entry.children.isEmpty || payload != nil || Subagent.hasReport(entry.result)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture {
                    guard hasDetail else { return }
                    expanded.toggle()  // un-animated: see ToolCallRow's tap handler
                }
            if expanded, hasDetail {
                SubagentActivityStream(
                    children: entry.children,
                    fallbackReport: payload == nil ? report : nil,
                    fallbackPayload: payload)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            WorkerStatusGlyph(state: state)
            Text(presentation?.headline ?? Subagent.headline(entry.call))
                .font(.callout)
                .foregroundStyle(AppTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if hasDetail {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// The multi-agent card for a **plan-dispatched** fan-out: one `nucleic_delegate_plan` call that
/// spawned a whole batched task list at once. Same gold "Multiple Workers" language as the
/// `Task`-wave `OrchestrationCard`, but built from a different source — and that difference is the
/// whole design:
///
/// - A `Task` wave is N tool calls, so each agent's status and report live in its own tool result.
///   A plan is ONE call returning only worker *ids*; results come back later through
///   `nucleic_supervise`. So each row resolves its worker's **live session state** from the store
///   instead, which also means the card keeps updating after the call itself has settled.
/// - Rows are grouped by batch (with its stated purpose), because a batch is the unit the
///   supervisor acts on — the card should show the same shape the orchestrator planned in.
///
/// A plan can dispatch far more workers than belong inline, so the list is capped and the remainder
/// is handed to the Workers panel, which is built for exactly this (full session rows, live status,
/// scrollable). Tapping any row opens that worker's session.
private struct OrchestrationPlanCard: View {
    @Environment(\.appPalette) private var palette
    @Environment(AppStore.self) private var store
    let call: ToolCall
    let result: ToolResult?
    let finished: Bool
    var presentation: ToolCardPresentation.DelegatedPlan? = nil
    /// Opens the Workers panel; nil hides the "view all" affordance (see `TranscriptRow`'s
    /// `onOpenWorkers` — the ephemeral chat window has no panels to reveal).
    var onOpenWorkers: (() -> Void)?

    /// How many worker rows the card lists before deferring to the panel. Sized to stay a transcript
    /// card rather than a scrolling list of its own. Its rows are eager within the card, so an
    /// unbounded fan-out would still stall the main thread the way `SubagentActivityStream` guards
    /// against.
    private static let inlineLimit = 8

    private let accent = AppTheme.orchestra
    @State private var expanded = true

    private var batches: [PlanBatch]? {
        presentation?.batches ?? DelegatedPlan.batches(call: call, result: result)
    }
    private var denial: String? {
        presentation?.denial ?? DelegatedPlan.denial(result)
    }
    private var workers: [PlanWorker] { (batches ?? []).flatMap(\.workers) }

    /// Live state per worker, resolved from the open chat's projected worker tree — a plan's tool
    /// result never carries it. The derivation lives in the projection, so a peer-owned supervisor's
    /// plan card reads its fan-out exactly as a local one does.
    ///
    /// Built ONCE per render in `body` and threaded down, never re-derived per row: it walks the
    /// whole tree, so evaluating it inside a row (or worse, inside a filter closure) would cost
    /// O(workers x tree) on every streaming update. Same discipline as `Subagent.hasReport`'s
    /// O(1) probe — these cards re-render constantly while a fan-out runs.
    ///
    /// Every worker the plan names gets an entry, including ones the projection carries no row for:
    /// those resolve `.unknown` rather than inheriting the "assume running" default, which is what
    /// left a card claiming Working forever for a worker that was never going to report.
    private var workerStates: [SessionID: WorkerRunState] {
        let wanted = Set(workers.map(\.sessionID))
        guard !wanted.isEmpty else { return [:] }
        var out = [SessionID: WorkerRunState](
            uniqueKeysWithValues: wanted.map { ($0, WorkerRunState.unknown) })
        // From the open chat's snapshot, not its tree: a plan card draws a worker's run state and
        // nothing else about it, so a worker streaming prose must not re-render every card.
        let projected = store.openSessionPresentation.workerRunStates
        for id in wanted {
            if let state = projected[id] { out[id] = WorkerRunState(state) }
        }
        return out
    }

    /// Overall status: a denial or any failed/unspawnable worker fails the card; any worker still
    /// running or queued keeps it working; otherwise done. A dispatch whose result hasn't landed
    /// yet is working — the plan is in flight.
    private func overall(_ states: [SessionID: WorkerRunState]) -> WorkerRunState {
        if denial != nil { return .failed }
        guard let batches else { return finished ? .failed : .running }
        if batches.contains(where: { !$0.rejected.isEmpty }) { return .failed }
        let resolved = workers.map { states[$0.sessionID] ?? .running }
        if resolved.contains(where: { if case .failed = $0 { true } else { false } }) { return .failed }
        if resolved.contains(where: { if case .running = $0 { true } else { false } }) { return .running }
        // Same reason as the queued case below: a worker parked on a background watch hasn't
        // reported, and the card falling through to Done would say the plan landed before it did.
        if resolved.contains(where: \.isMonitoring) { return .monitoring }
        // A queued step hasn't reported, so the plan as a whole is still in flight — the card must
        // not fall through to Done just because nothing has started moving yet.
        if resolved.contains(where: \.isWaiting) { return .waiting }
        // Nothing is known about at least one worker — the projection carries no row for it at all.
        // Say that, rather than falling through to Done and claiming the plan landed on the
        // strength of a worker that never reported either way.
        if resolved.contains(where: { if case .unknown = $0 { true } else { false } }) {
            return .unknown
        }
        return resolved.isEmpty ? .running : .done
    }

    private func doneCount(
        _ workers: [PlanWorker], _ states: [SessionID: WorkerRunState]
    ) -> Int {
        workers.filter {
            if case .done = states[$0.sessionID] ?? .running { return true } else { return false }
        }.count
    }

    var body: some View {
        // Resolved once here and threaded down — see `workerStates`.
        let states = workerStates
        VStack(alignment: .leading, spacing: 0) {
            header(states)
                .contentShape(Rectangle())
                .onTapGesture { expanded.toggle() }  // un-animated: see ToolCallRow's tap handler
            if expanded {
                if let denial {
                    Divider().overlay(accent.opacity(0.18))
                    Text(denial)
                        .font(.callout)
                        .foregroundStyle(AppTheme.primaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                } else if let batches {
                    batchList(batches, states: states)
                }
            }
        }
        .background(accent.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.22), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// The batches, in plan order, with worker rows capped across the whole card (not per batch) so a
    /// plan whose first batch is huge still shows something of the later ones' existence.
    @ViewBuilder
    private func batchList(
        _ batches: [PlanBatch], states: [SessionID: WorkerRunState]
    ) -> some View {
        let total = workers.count
        var budget = Self.inlineLimit
        // Walk the batches once, handing each its share of what's left of the inline budget.
        let slices: [(batch: PlanBatch, shown: Int)] = batches.map { batch in
            let shown = min(batch.workers.count, max(0, budget))
            budget -= shown
            return (batch, shown)
        }
        let hidden = total - slices.reduce(0) { $0 + $1.shown }

        ForEach(slices, id: \.batch.id) { slice in
            Divider().overlay(accent.opacity(0.18))
            batchHeader(slice.batch, states: states, showsCount: batches.count > 1)
            ForEach(slice.batch.workers.prefix(slice.shown)) { worker in
                workerRow(worker, state: states[worker.sessionID] ?? .running)
            }
            if !slice.batch.rejected.isEmpty {
                rejectedNote(slice.batch.rejected)
            }
        }
        if hidden > 0 || onOpenWorkers != nil {
            Divider().overlay(accent.opacity(0.18))
            viewAll(hidden: hidden, total: total)
        }
    }

    /// A batch's own line: name, purpose, and its progress — the group the supervisor waits on.
    private func batchHeader(
        _ batch: PlanBatch, states: [SessionID: WorkerRunState], showsCount: Bool
    ) -> some View {
        let done = doneCount(batch.workers, states)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(batch.name.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accent)
                .lineLimit(1)
            if let purpose = batch.purpose {
                Text("· \(purpose)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if showsCount, !batch.workers.isEmpty {
                Text("\(done)/\(batch.workers.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 2)
    }

    /// One dispatched worker: live status glyph + its task label. Tapping opens that worker's own
    /// session — the only place its work is visible, since a plan worker reports to the supervisor
    /// rather than back through this call.
    private func workerRow(_ worker: PlanWorker, state: WorkerRunState) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            WorkerStatusGlyph(state: state)
            Text(worker.task)
                .font(.callout)
                .foregroundStyle(AppTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .contentShape(Rectangle())
        // Opened through the projected tree, so the worker is addressed with its owner's host — a
        // peer's plan card opens its worker on that Mac instead of missing it in the local list.
        .onTapGesture {
            guard let node = store.openSessionWorkers.tree?.workers
                .first(where: { $0.row.sessionID == worker.sessionID })
            else { return }
            store.openSession(
                SessionSummary(row: node.row, localHostID: store.projectionLocalHostID))
        }
        .help("Open this subagent's session")
    }

    /// Tasks Nucleic could not spawn — surfaced so a short plan doesn't silently read as complete.
    private func rejectedNote(_ rejected: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(palette.danger)
                .frame(width: 16)
            Text(
                rejected.count == 1
                    ? "1 task could not be dispatched: \(rejected[0])"
                    : "\(rejected.count) tasks could not be dispatched")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 6)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    /// The overflow affordance: a plan can spawn far more workers than belong in a transcript card,
    /// so the rest live in the Workers panel, which this opens.
    private func viewAll(hidden: Int, total: Int) -> some View {
        Button {
            onOpenWorkers?()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                Text(hidden > 0
                    ? "View \(hidden) more in Subagents panel"
                    : "View all \(total) in Subagents panel")
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(accent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onOpenWorkers == nil)
    }

    private func header(_ states: [SessionID: WorkerRunState]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "rectangle.3.group.fill")
                .font(.body)
                .foregroundStyle(accent)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text("Multiple Subagents")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryText)
                Text(subtitle(states))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            WorkerStatusChip(state: overall(states))
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    /// "7 workers · 3 done · 2 batches" — the plan's shape at a glance. Falls back to the plan
    /// prose while the dispatch is still in flight, so the card says something useful immediately.
    private func subtitle(_ states: [SessionID: WorkerRunState]) -> String {
        guard let batches, !workers.isEmpty else {
            if denial != nil { return "Plan not dispatched" }
            return presentation?.planText ?? DelegatedPlan.planText(call) ?? "Dispatching plan…"
        }
        var parts = [
            "\(workers.count) subagent\(workers.count == 1 ? "" : "s")",
            "\(doneCount(workers, states)) done",
        ]
        if batches.count > 1 { parts.append("\(batches.count) batches") }
        return parts.joined(separator: " · ")
    }
}

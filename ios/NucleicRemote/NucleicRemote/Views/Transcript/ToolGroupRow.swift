import SwiftUI
import HydrangeaProtocol

// MARK: - The quiet rail
//
// Tool calls read as an aligned list under one hairline rail rather than a stack of grey boxes.
// A transcript is mostly tool calls, and giving each its own filled, bordered container turned
// the conversation into a wall of chrome — the prose that matters got the same visual weight as
// a `Read`. Here the rail carries the grouping, a fixed icon gutter keeps every tool name on one
// x so the column scans, and the box only appears where it earns its keep: the tinted panel a
// single line opens into when you actually want that call's input and result.

/// Shared geometry for the rail, so a line, its lock trail, and its expanded panel all align to
/// the same two columns however deeply they're nested.
enum ToolRailMetrics {
    /// The hairline itself.
    static let rail: CGFloat = 2
    /// Hairline to icon gutter.
    static let railGap: CGFloat = 9
    /// The icon column, so every tool name starts at one x.
    static let gutter: CGFloat = 17
    /// Icon gutter to name.
    static let iconGap: CGFloat = 6
    /// Leading inset for content that should line up with a row's *text*, not its glyph.
    static let textInset: CGFloat = gutter + iconGap
    /// Between two call lines in a run — tight enough to read as one list, since the transcript's
    /// own 14pt row gap already separates the run from the prose around it.
    static let lineSpacing: CGFloat = 9
}

/// The hairline a run of tool lines hangs off. Draws no fill and no border: nested inside a gold
/// delegation card it adds a rule, not another box.
struct ToolRail<Content: View>: View {
    /// Overrides the hairline colour — the danger tint when a call in the run failed.
    var tint: Color? = nil
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: ToolRailMetrics.railGap) {
            Capsule(style: .continuous)
                .fill(tint ?? Color.primary.opacity(0.12))
                .frame(width: ToolRailMetrics.rail)
            VStack(alignment: .leading, spacing: ToolRailMetrics.lineSpacing) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One tool call as a single line on the rail: glyph, name, and a one-line gist of what it was
/// asked to do. Tapping opens *that* line into a tinted panel with its full input, its result,
/// and the files it touched — so opening one call in a run of ten doesn't unfold the other nine.
struct ToolCallLine: View {
    let group: ToolGroup
    @State private var expanded = false
    /// The icon column grows with the text size, so a glyph never runs into the tool's name at the
    /// largest app Text size (a fixed 17 pt column let the terminal glyph touch "hash").
    @ScaledMetric(relativeTo: .caption) private var gutter = ToolRailMetrics.gutter
    private var textInset: CGFloat { gutter + ToolRailMetrics.iconGap }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: { summary }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            // Folded lock-lifecycle lines read as part of the call (always visible, not gated by
            // expand), so the lock brackets its edit rather than sorting after it — as on the Mac.
            if !group.lockLines.isEmpty {
                LockLinesSection(locks: group.lockLines)
                    .padding(.leading, textInset)
            }
            if expanded {
                ToolCallPanel(group: group)
                    .padding(.leading, textInset)
            }
        }
    }

    private var summary: some View {
        HStack(alignment: .firstTextBaseline, spacing: ToolRailMetrics.iconGap) {
            Image(systemName: ToolGlyph.icon(group.name))
                .font(.caption)
                .foregroundStyle(group.isError ? Palette.danger : .secondary)
                .frame(width: gutter, alignment: .leading)
            Text(group.displayName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(group.isError ? Palette.danger : .primary)
                .layoutPriority(1)
            Text(group.displayDetail)
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(truncation)
            Spacer(minLength: 4)
            if !group.finished { ProgressView().controlSize(.mini) }
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
        }
        .contentShape(Rectangle())
    }

    /// A bare path is identified by its tail, so clip its middle; a command or a sentence reads
    /// from the front, so clip its tail.
    private var truncation: Text.TruncationMode {
        let detail = group.displayDetail
        return detail.contains("/") && !detail.contains(" ") ? .middle : .tail
    }
}

/// The panel one tool line opens into: its input, its result, and the files it changed, inset
/// under the line's text column and tinted rather than boxed in grey — accent normally, danger
/// when the call failed.
private struct ToolCallPanel: View {
    let group: ToolGroup

    private var tint: Color { group.isError ? Palette.danger : Palette.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tint.opacity(0.16), lineWidth: 1))
    }

    /// Only shell tools carry a literal command worth structuring (a git commit); everything else
    /// keeps the plain input block, so a non-shell input can't be misread as a commit.
    private var isShellTool: Bool { group.name == "Bash" || group.name == "Shell" }

    @ViewBuilder private var content: some View {
        let input = group.input.approvalDetail
        // A git commit reads as a structured commit card (subject + Markdown body); a multi-step or
        // destructive shell pipeline reads as a compact step list (deletes flagged in red) — both
        // like the Mac, with the literal command one tap away under "Show command". Everything else
        // keeps the plain input block.
        if isShellTool, let commit = GitCommitSummary.parse(input) {
            GitCommitCard(commit: commit, rawCommand: input)
        } else if isShellTool, let summary = HostCommandSummary.summary(for: input),
                  summary.invocations.count > 1 || summary.isDestructive
                    || summary.invocations.contains(where: { $0.control != nil }) {
            HostCommandBreakdown(summary: summary, showPurpose: false)
            CommandDisclosure(command: input, accent: Palette.accent)
        } else if !input.isEmpty {
            ToolOutputBlock(label: "Input", text: input)
        }
        if let result = group.result {
            ToolResultSection(result: result, isError: group.isError)
        }
        if !group.fileChanges.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(group.fileChanges, id: \.path) { change in
                    Label(change.path, systemImage: ToolGlyph.fileChange(change.change))
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }
}

/// A lone tool call — one line on its own short rail, so a single call and a run of them read the
/// same way.
struct ToolCallCard: View {
    let group: ToolGroup

    var body: some View {
        ToolRail(tint: group.isError ? Palette.danger.opacity(0.45) : nil) {
            ToolCallLine(group: group)
        }
    }
}

/// A run of two or more consecutive tool calls: one aligned list under a single rail — the mobile
/// echo of the Mac's `ToolGroupRow`. A long run shows its first few lines and folds the rest
/// behind a "N more", which carries a spinner and a lock glyph when the calls it hides are still
/// running or still holding a file lock, so collapsing never hides live state.
struct ToolBlockCard: View {
    let groups: [ToolGroup]
    @State private var showAll = false

    /// A collapsed run shows at most this many lines before the "N more".
    private static let collapsedLineLimit = 5

    private var shown: ArraySlice<ToolGroup> {
        showAll ? groups[...] : groups.prefix(Self.collapsedLineLimit)
    }
    private var hidden: ArraySlice<ToolGroup> {
        showAll ? [] : groups.dropFirst(Self.collapsedLineLimit)
    }

    /// The lock state of the last hidden call still waiting on or holding a lock — nil when every
    /// hidden call has released.
    private var hiddenLockState: NoteLock.State? {
        for group in hidden.reversed() {
            if let state = group.lockLines.last?.state, state != .released { return state }
        }
        return nil
    }

    var body: some View {
        ToolRail(tint: groups.contains(where: \.isError) ? Palette.danger.opacity(0.45) : nil) {
            ForEach(shown, id: \.toolCallID) { group in
                ToolCallLine(group: group)
            }
            if !hidden.isEmpty || showAll { moreToggle }
        }
    }

    private var moreToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { showAll.toggle() }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: ToolRailMetrics.iconGap) {
                Image(systemName: showAll ? "chevron.up" : "ellipsis")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: ToolRailMetrics.gutter, alignment: .leading)
                Text(showAll ? "Show fewer" : "\(hidden.count) more")
                    .font(.caption.weight(.medium))
                if let lockState = hiddenLockState {
                    Image(systemName: LockLineStyle.icon(lockState))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                if hidden.contains(where: { !$0.finished }) { ProgressView().controlSize(.mini) }
                Spacer(minLength: 0)
            }
            .foregroundStyle(Palette.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Delegation & multi-agent cards
//
// Two things land here: Claude Code's own subagents, spawned through the `Task` tool, and
// Nucleic's managed workers, spawned through `nucleic_worker`. Both are delegated work, so both
// get the orchestra gold that sets them apart from the agent's own tool calls: a lone spawn
// becomes a `SubagentCard` (which names itself Worker or Subagent accordingly), and a parallel
// wave becomes an `OrchestrationCard`. Both build from the projection's nested `children` (the
// delegate's inner Read/Bash/Edit/thinking), mirroring the Mac at phone fidelity.

/// The lifecycle state of a spawned agent, read from its group: not finished → still working;
/// an error result → failed; otherwise → done. Shared by the worker and `Task` cards, so the
/// two speak one status vocabulary.
enum WorkerRunState {
    case running, done, failed

    init(group: ToolGroup) {
        if !group.finished { self = .running }
        // A `Task` subagent surfaces failure as an error result. A `nucleic_worker` worker
        // instead returns a *non-error* result whose JSON envelope carries `{"ok": false}` (or
        // `{"denied": true}`) in-band, so read that too — otherwise a failed worker reads "Done".
        else if group.isError || Subagent.workerFailed(group) { self = .failed }
        else { self = .done }
    }

    var label: String {
        switch self {
        case .running: "Working"
        case .done: "Done"
        case .failed: "Failed"
        }
    }

    var color: Color {
        switch self {
        case .running: Palette.orchestra
        case .done: Palette.success
        case .failed: Palette.danger
        }
    }
}

/// The human-facing bits of a `Task` tool call, so the subagent cards agree on what to show.
enum Subagent {
    /// The subagent flavor (`subagent_type`: "Explore", "general-purpose", …), or nil.
    static func type(_ group: ToolGroup) -> String? {
        let raw = group.input["subagent_type"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// The one-line task the parent handed the subagent: a `nucleic_worker` worker's `task`
    /// label, or a `Task` subagent's `description`, falling back to the full `prompt`, then a
    /// generic label.
    static func taskLabel(_ group: ToolGroup) -> String {
        if let task = group.input["task"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
            return task
        }
        if let description = group.input["description"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
            return description
        }
        if let prompt = group.input["prompt"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            return prompt
        }
        return "Subagent task"
    }

    /// "Explore — find the composer", joining the flavor and task for a compact one-liner.
    static func headline(_ group: ToolGroup) -> String {
        let label = taskLabel(group)
        if let type = type(group) { return "\(type) — \(label)" }
        return label
    }

    /// The subagent's returned report, or nil while it's still working / reported nothing.
    static func report(_ group: ToolGroup) -> String? {
        guard let result = group.result else { return nil }
        // A `nucleic_worker` worker returns a JSON envelope — surface its actual `output` (or
        // failure `message`) rather than a one-line gist of the raw `{ok,session_id,…}` object. A
        // `Task` subagent returns prose, which falls through unchanged — via `resultText`, so a
        // report delivered as an MCP content array reads as the report and not as "[1 items]".
        if let worker = workerText(result.resultText), !worker.isEmpty { return worker }
        let text = result.resultText
        return text.isEmpty ? nil : text
    }

    /// Whether a `nucleic_worker` worker result reports failure — a `{"ok": false}` completion
    /// or a `{"denied": true}` refusal, both delivered as non-error tool results. False for any
    /// other tool (a `Task` subagent, whose failure is an error result handled separately).
    static func workerFailed(_ group: ToolGroup) -> Bool {
        guard let result = group.result,
              let envelope = workerEnvelope(result.resultText) else { return false }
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
    /// signature keys (`ok` / `denied`) so an arbitrary JSON-shaped tool result isn't mistaken for
    /// one. Nil for anything that isn't a worker envelope.
    private static func workerEnvelope(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["ok"] != nil || object["denied"] != nil
        else { return nil }
        return object
    }
}

/// A small leading status glyph for a worker — a gold spinner while it works, a green check or
/// red cross once it settles.
struct WorkerStatusGlyph: View {
    let state: WorkerRunState
    var body: some View {
        Group {
            switch state {
            case .running: ProgressView().controlSize(.mini).tint(Palette.orchestra)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.success)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(Palette.danger)
            }
        }
        .font(.caption).frame(width: 16)
    }
}

/// A status pill (spinner / check / cross + word) for the header of a worker card.
struct WorkerStatusChip: View {
    let state: WorkerRunState
    var body: some View {
        HStack(spacing: 4) {
            WorkerStatusGlyph(state: state).frame(width: 14)
            Text(state.label)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(state.color)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(state.color.opacity(0.14), in: Capsule())
    }
}

/// One delegated agent as a gold card — a Nucleic-managed worker (`nucleic_worker`) or a
/// provider-native subagent (`Task`), which the header names accordingly: its type and the task
/// it was given, a live Working / Done / Failed status, and — on expand — its nested activity
/// stream (or, for a replayed transcript with none, its returned report). Mirrors the Mac's
/// `SubagentCard`.
struct SubagentCard: View {
    let group: ToolGroup
    @State private var expanded = false
    /// Scales with the text size so the glyph never touches the title at the largest Text size.
    @ScaledMetric(relativeTo: .callout) private var iconWidth: CGFloat = 18

    private var state: WorkerRunState { WorkerRunState(group: group) }
    private var report: String? { Subagent.report(group) }
    private var hasDetail: Bool { !group.children.isEmpty || report != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture {
                    guard hasDetail else { return }
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                }
            if expanded, hasDetail {
                Divider().overlay(Palette.orchestra.opacity(0.2))
                SubagentActivityStream(children: group.children, fallbackReport: report)
            }
        }
        .background(Palette.orchestra.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.orchestra.opacity(0.3), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "person.2.fill")
                    .font(.callout).foregroundStyle(Palette.orchestra).frame(width: iconWidth)
                (Text("Subagent")
                    + (Subagent.type(group).map { Text(" · \($0)").foregroundColor(.secondary) } ?? Text("")))
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 6)
                WorkerStatusChip(state: state)
                if hasDetail {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text(Subagent.taskLabel(group))
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(expanded ? nil : 2).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

/// A multi-agent fan-out: a wave of two or more delegates spawned together. The header sums up
/// the wave (count + overall status); each one is its own row that expands independently to
/// reveal its activity stream and report. Mirrors the Mac's `OrchestrationCard`.
struct OrchestrationCard: View {
    let groups: [ToolGroup]
    @ScaledMetric(relativeTo: .callout) private var iconWidth: CGFloat = 18

    /// Overall wave status: failed if any failed, else running if any is still working, else done.
    private var overall: WorkerRunState {
        let states = groups.map { WorkerRunState(group: $0) }
        if states.contains(where: { if case .failed = $0 { true } else { false } }) { return .failed }
        if states.contains(where: { if case .running = $0 { true } else { false } }) { return .running }
        return .done
    }
    private var doneCount: Int { groups.filter(\.finished).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ForEach(groups, id: \.toolCallID) { group in
                Divider().overlay(Palette.orchestra.opacity(0.18))
                OrchestrationAgentRow(group: group)
            }
        }
        .background(Palette.orchestra.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.orchestra.opacity(0.3), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "rectangle.3.group.fill")
                .font(.callout).foregroundStyle(Palette.orchestra).frame(width: iconWidth)
            VStack(alignment: .leading, spacing: 1) {
                Text("Multiple Subagents")
                    .font(.callout.weight(.semibold))
                Text("\(groups.count) subagents · \(doneCount) done")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            WorkerStatusChip(state: overall)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

/// One agent within a fan-out: a one-line status header that expands on tap to reveal that
/// agent's own activity stream — and, failing that, its returned report. Each row tracks its own
/// expansion so agents open independently.
private struct OrchestrationAgentRow: View {
    let group: ToolGroup
    @State private var expanded = false

    private var state: WorkerRunState { WorkerRunState(group: group) }
    private var report: String? { Subagent.report(group) }
    private var hasDetail: Bool { !group.children.isEmpty || report != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .contentShape(Rectangle())
                .onTapGesture {
                    guard hasDetail else { return }
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                }
            if expanded, hasDetail {
                SubagentActivityStream(children: group.children, fallbackReport: report)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            WorkerStatusGlyph(state: state)
            Text(Subagent.headline(group))
                .font(.caption).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 6)
            if hasDetail {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// A delegate's nested activity — the calls, thinking, and prose it produced — rendered with the
/// same row views the main transcript uses, recursing into nested delegates' own cards. Falls
/// back to the returned report when there's no captured inner activity (a replayed transcript).
private struct SubagentActivityStream: View {
    let children: [TranscriptItem]
    var fallbackReport: String? = nil

    var body: some View {
        if !children.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                // Same lock-run gathering as the main transcript — a worker's own edits produce
                // the same trail, and it must not push its actual work off the screen.
                ForEach(TranscriptDisplay.rows(children)) { row in
                    TranscriptDisplayRowView(row: row)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let fallbackReport {
            Text(fallbackReport)
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 10)
        }
    }
}

/// A labeled block of a tool's text — an input, a command's output, a result.
///
/// Long text clamps to a readable stub with a Show more/Show less toggle. The blocks this
/// replaces capped their height at 220pt instead, which sliced the text off mid-line with no way
/// to reach the rest — the failing case being exactly the one you open a tool call for: a build
/// whose error is at the bottom of a long log.
struct ToolOutputBlock: View {
    let label: String
    let text: String
    var mono: Bool = true
    var danger: Bool = false
    /// A collapsed block shows at most this many lines.
    var collapsedLines: Int = 12

    @State private var expanded = false

    private var lineCount: Int { text.reduce(1) { $1.isNewline ? $0 + 1 : $0 } }
    /// Whether the clamp actually hides something. A long *single* line wraps past the limit too,
    /// so estimate that case by length rather than leaving it clipped with no way out.
    private var isClamped: Bool { lineCount > collapsedLines || text.count > collapsedLines * 60 }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            Text(text)
                .font(mono ? .caption.monospaced() : .caption)
                .foregroundStyle(danger ? Palette.danger : .secondary)
                .textSelection(.enabled)
                .lineLimit(expanded ? nil : collapsedLines)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isClamped {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    Text(expanded ? "Show less" : "Show more")
                        .font(.caption2.weight(.medium)).foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// A tool's result. The sandbox execution tools (`host_exec`, `mac_vm_exec`, `linux_vm_exec`,
/// `linux_container` exec) return a `{exit_code, stdout, stderr}` envelope, which reads as an
/// exit-status line plus its streams as separate blocks; everything else is one block of the
/// result text.
struct ToolResultSection: View {
    let result: JSONValue
    var isError: Bool = false

    var body: some View {
        if let exec = SandboxExecResult(result) {
            VStack(alignment: .leading, spacing: 8) {
                ExitStatusLine(exitCode: exec.exitCode)
                if !exec.stdout.isEmpty { ToolOutputBlock(label: "Output", text: exec.stdout) }
                if !exec.stderr.isEmpty {
                    // Stderr is where build tools put warnings as well as errors, so tint it by
                    // the command's actual outcome rather than by which stream it arrived on.
                    ToolOutputBlock(label: "Stderr", text: exec.stderr, danger: !exec.succeeded)
                }
                if exec.isEmpty {
                    Text("No output").font(.caption2).foregroundStyle(.tertiary)
                }
            }
        } else {
            let text = result.resultText
            if !text.isEmpty {
                ToolOutputBlock(label: isError ? "Error" : "Result", text: text, danger: isError)
            }
        }
    }
}

/// How a command exited, stated plainly — green for 0, red for anything else.
struct ExitStatusLine: View {
    let exitCode: Int
    private var ok: Bool { exitCode == 0 }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
            Text(ok ? "exit 0" : "exit \(exitCode)")
        }
        .font(.caption2.weight(.medium).monospacedDigit())
        .foregroundStyle(ok ? Palette.success : Palette.danger)
    }
}

/// The leading glyph and muted one-liner for a lock line folded onto a tool card — the phone echo
/// of the Mac's `LockLineStyle`.
enum LockLineStyle {
    static func icon(_ state: NoteLock.State) -> String {
        switch state {
        case .waiting: return "hourglass"
        case .acquired: return "lock.fill"
        case .released: return "lock.open"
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
/// path, matching the card's secondary detail styling. The phone echo of the Mac's `LockLineRow`.
struct LockLineRow: View {
    let lock: NoteLock
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(LockLineStyle.lines(lock).enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: LockLineStyle.icon(lock.state))
                        .font(.caption2).foregroundStyle(.tertiary).frame(width: 15)
                    Text(line)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// The whole lock trail folded onto one tool card — the phone echo of the Mac's
/// `LockLinesSection`. A short trail (an ordinary edit's waiting → acquired → released) stays
/// literal; a long one — a supervising turn holding the lock for every file its workers touch —
/// collapses to one summary line that expands into a `LockDigest`: one entry per path at its
/// latest state, grouped under its directory so a shared prefix is written once.
struct LockLinesSection: View {
    let locks: [NoteLock]
    /// Trails at or below this many events render as plain lines (the common edit card).
    static let inlineLimit = 4
    @State private var expanded = false

    var body: some View {
        if locks.count <= Self.inlineLimit {
            VStack(alignment: .leading, spacing: 2) {
                // Locks taken in series collapse onto one line (paths truncated by `pathList`).
                ForEach(Array(LockDigest.mergingRuns(locks).enumerated()), id: \.offset) { _, lock in
                    LockLineRow(lock: lock)
                }
            }
        } else {
            let digest = LockDigest(locks)
            VStack(alignment: .leading, spacing: 5) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: { summary(digest) }
                    .buttonStyle(.plain)
                if expanded { LockDigestBody(digest: digest) }
            }
        }
    }

    private func summary(_ digest: LockDigest) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: LockLineStyle.icon(digest.dominantState))
                .font(.caption2).foregroundStyle(.tertiary).frame(width: 15)
            Text(digest.headline)
                .font(.caption).foregroundStyle(.secondary)
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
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
                    if sections.count > 1 {
                        HStack(spacing: 5) {
                            Image(systemName: LockLineStyle.icon(section.state))
                                .font(.system(size: 9)).foregroundStyle(.tertiary)
                            Text("\(LockDigest.sectionTitle(section.state)) · \(section.count)")
                                .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(section.directories, id: \.directory) { directory in
                        group(directory)
                    }
                }
            }
        }
        .padding(.leading, 21)
    }

    @ViewBuilder
    private func group(_ directory: LockDigest.Directory) -> some View {
        if let path = directory.singlePath {
            Text(path)
                .font(.caption2.monospaced()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text(directory.directory.isEmpty ? "./" : "\(directory.directory)/")
                    .font(.caption2.monospaced()).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
                Text(directory.files.joined(separator: ", "))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
            }
        }
    }
}

/// SF Symbols for the common tools + file-change kinds, so a glance reads the action.
enum ToolGlyph {
    static func icon(_ name: String) -> String {
        if AskUserQuestion.matches(toolName: name) { return "questionmark.bubble" }
        switch name {
        case "Bash", "Shell": return "terminal"
        case "Read": return "doc.text"
        case "Edit", "Write", "MultiEdit", "NotebookEdit": return "pencil"
        case "Grep", "Glob", "Search": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Task", "Agent", ToolGroup.orchestraWorkerToolName,
            ToolGroup.legacyOrchestraWorkerToolName: return "person.2"
        case "TodoWrite": return "checklist"
        case ExitPlanMode.toolName, PlanReview.toolName, PlanReview.qualifiedToolName:
            return "list.bullet.clipboard"
        case HostCommandSummary.hostExecToolName: return "desktopcomputer"
        // The VM/container tools each get their own glyph — a screen for computer-use, a box for
        // a container — so they don't all collapse into the generic wrench.
        default: return SandboxToolDisplay.icon(for: name) ?? "wrench.and.screwdriver"
        }
    }
    static func fileChange(_ kind: FileChange.ChangeKind) -> String {
        switch kind {
        case .add: return "plus.circle"
        case .update: return "pencil.circle"
        case .delete: return "minus.circle"
        case .rename: return "arrow.triangle.branch"
        }
    }
}

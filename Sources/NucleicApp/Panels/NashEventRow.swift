import SwiftUI
import NucleicCore

// How one nash emission reads in the Nash Viewer — the words, the direction, and the accent.
//
// Presentation lives here rather than on `NashEvent` so the model keeps only the structured facts
// nash reported. The organizing idea: nash's whole point is that it sees *data moving*, so the
// three kinds that carry bytes (redirect, `$(…)`, pipe) all render as the same `source ──▸ dest`
// flow with the payload one click away, and the kinds that merely narrate shell state stay quiet
// and gray behind them.

// MARK: - Flow shapes

/// A redirection read as a sentence: which way the bytes went, between what, and under which verb.
///
/// nash reports the operator as written (`>`, `>>`, `2>`, `<<<`); an operator is not a sentence, so
/// this turns it into one. The fd becomes its stream name and the target its file name, which is
/// what makes `2> /tmp/build/err.log` read as "stderr ▸ err.log · overwrote".
struct NashRedirectFlow {
    /// Which end the bytes started at. Drives the arrow and which side the file sits on.
    enum Direction { case output, input }

    let direction: Direction
    let source: String
    let destination: String
    /// Plain-English operator ("overwrote", "appended to", "read from").
    let verb: String
    /// Full path when the target is a real file — the second line, since the flow line shows only
    /// the file name.
    let path: String?

    init(op: String, fd: Int, target: String?) {
        // nash prefixes the fd onto the operator for stderr (`2>`); the fd is already a field, so
        // match on the operator alone.
        let bare = op.drop { $0.isNumber }
        let isInput = bare.hasPrefix("<")
        direction = isInput ? .input : .output

        let stream = switch fd {
        case 0: "stdin"
        case 1: "stdout"
        case 2: "stderr"
        default: "fd \(fd)"
        }
        // Heredocs and here-strings have no path — their body *is* the source, so name the shape.
        let other = target.map { ($0 as NSString).lastPathComponent }
            ?? (bare == "<<" ? "here-doc" : bare == "<<<" ? "here-string" : "inline data")
        source = isInput ? other : stream
        destination = isInput ? stream : other
        path = target

        verb = switch bare {
        case ">", ">|": "overwrote"
        case ">>": "appended to"
        case "<": "read from"
        case "<>": "read and wrote"
        case "<<": "fed a here-doc to"
        case "<<<": "fed a here-string to"
        default: "wrote to"
        }
    }
}

/// One pipe link read as a sentence: the command that produced the bytes and the one that consumed
/// them, resolved from the pipeline's exec events when those have arrived.
///
/// A link is reported by its tee the moment the producer closes its end, which can beat the
/// producer's own exec event to the host — so `stagesResolved` is false for a beat after a pipe
/// row appears, and the row falls back to naming the bare stage indices.
struct NashPipeFlow {
    let producer: String
    let consumer: String
    let fromIndex: Int
    let toIndex: Int
    let pipelineID: Int
    let stagesResolved: Bool
    /// Every stage of the pipeline in order, when known — the expansion's chain diagram.
    let stages: [Int: NashPipelineStage]

    init(pipelineID: Int, fromIndex: Int, toIndex: Int, stages: [Int: NashPipelineStage]) {
        self.pipelineID = pipelineID
        self.fromIndex = fromIndex
        self.toIndex = toIndex
        self.stages = stages
        producer = stages[fromIndex]?.command ?? "stage \(fromIndex)"
        consumer = stages[toIndex]?.command ?? "stage \(toIndex)"
        stagesResolved = stages[fromIndex] != nil && stages[toIndex] != nil
    }

    /// Total stages, from whichever stage reported the pipeline's length.
    var length: Int? { stages.values.first?.length }
}

// MARK: - Presentation

extension NashEvent.Kind {
    /// Categorical accent. Only the three data-flow kinds get a hue of their own — those are what
    /// the panel exists to show. The shell-activity kinds stay neutral so a burst of `exec` rows
    /// can't drown out the one `pipe` row you opened the panel to find, and the two problem kinds
    /// take the palette's warning colors.
    func accent(_ palette: AppPalette) -> Color {
        switch self {
        case .redirect: palette.accent
        case .pipe: palette.active
        case .cmdsub: palette.paused
        case .exec, .cd, .export: palette.neutral
        case .fallback: palette.attention
        case .dropped: palette.danger
        }
    }
}

extension NashEvent {
    /// Everything worth matching a search against — including the facts the row shows as structure
    /// rather than text (a redirect's full path, a pipe's stage commands) and nash's payload hash,
    /// so searching for what you can see always works.
    func matches(_ needle: String, pipeStages: [Int: NashPipelineStage]) -> Bool {
        if summary.localizedCaseInsensitiveContains(needle) { return true }
        if detail?.localizedCaseInsensitiveContains(needle) == true { return true }
        if preview?.localizedCaseInsensitiveContains(needle) == true { return true }
        if hash?.localizedCaseInsensitiveContains(needle) == true { return true }
        return pipeStages.values.contains { $0.command.localizedCaseInsensitiveContains(needle) }
    }

    /// The one-line taste of the payload shown on a collapsed row: its first non-blank line. Enough
    /// to recognize `{"token":…` or `#!/bin/sh` without opening anything.
    var previewTeaser: String? {
        guard let preview else { return nil }
        guard let line = preview.split(whereSeparator: \.isNewline)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else { return nil }
        return String(line.prefix(200))
    }
}

/// Environment-variable names that read as credential-shaped. nash reports names but never values
/// (docs/NASH.md §5.4) precisely so this classification can happen host-side without secret risk —
/// the name alone is the signal worth flagging.
private let sensitiveNameMarkers = ["SECRET", "TOKEN", "PASSWORD", "PASSWD", "CREDENTIAL", "APIKEY", "PRIVATE"]

private func looksSensitive(_ name: String) -> Bool {
    let upper = name.uppercased()
    if sensitiveNameMarkers.contains(where: upper.contains) { return true }
    // `_KEY`/`KEY_` but not `KEYBOARD` or `MONKEY`.
    return upper.hasSuffix("_KEY") || upper.hasPrefix("KEY_") || upper == "KEY"
}

// MARK: - Row

/// One emission: a quiet meta line (kind, time, emitter, size), the kind's own content line, and —
/// for the kinds that intercepted bytes — a disclosure onto the payload itself.
struct NashEventRow: View {
    let event: NashEvent
    /// Resolved stage commands, for a `pipe` row. Empty for every other kind.
    let pipeStages: [Int: NashPipelineStage]
    /// Only worth a column when the session has more than one emitter; otherwise every row would
    /// repeat "Agent".
    let showsEnvironment: Bool
    let isExpanded: Bool
    let toggle: () -> Void

    @Environment(\.appPalette) private var palette
    @State private var hovering = false

    private var accent: Color { event.kind.accent(palette) }
    private var hasPayload: Bool { event.preview != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            metaLine
            content
            if let teaser = event.previewTeaser, !isExpanded {
                Text(teaser)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if isExpanded, let preview = event.preview {
                NashPayloadInspector(event: event, preview: preview, pipeStages: pipeStages, tint: accent)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? AppTheme.surface.opacity(0.6) : .clear, in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        // The whole row is the disclosure target — a 10pt chevron is a poor click target in a
        // narrow sidebar, and a row with no payload simply has nothing to toggle.
        .onTapGesture { if hasPayload { toggle() } }
        .onHover { hovering = $0 }
        .textSelection(.enabled)
        .contextMenu {
            Button("Copy Summary") { Clipboard.copy(event.summary) }
            if let preview = event.preview {
                Button("Copy Payload") { Clipboard.copy(preview) }
            }
        }
    }

    // MARK: Meta line

    private var metaLine: some View {
        HStack(spacing: 5) {
            Image(systemName: event.kind.systemImage)
                .font(.system(size: 9))
                .foregroundStyle(accent)
            Text(event.kind.badge)
                .font(.caption2.weight(.medium))
                .foregroundStyle(accent)
            Text(event.at, format: .dateTime.hour().minute().second())
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
            if showsEnvironment {
                Label(event.environment.label, systemImage: event.environment.systemImage)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .help("Emitted by \(event.environment.label)")
            }
            Spacer(minLength: 4)
            trailingMeta
        }
    }

    @ViewBuilder
    private var trailingMeta: some View {
        if let bytes = event.bytes {
            Text(NashEventLog.formatBytes(bytes))
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(bytes == 0 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(accent))
                .help(event.truncated
                    ? "\(bytes) bytes crossed; nash captured only the head"
                    : "\(bytes) bytes crossed")
        }
        if hasPayload {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: Per-kind content

    @ViewBuilder
    private var content: some View {
        switch event.details {
        case .command(let argv, let cwd, let exitCode, let durationMs, let pipeline):
            commandContent(argv: argv, cwd: cwd, exitCode: exitCode, durationMs: durationMs, pipeline: pipeline)
        case .directory(let from, let to):
            primary(Text(to).font(.caption.monospaced()))
            secondary("from \(from)")
        case .environment(let op, let names):
            environmentContent(op: op, names: names)
        case .redirect(let op, let fd, let target):
            let flow = NashRedirectFlow(op: op, fd: fd, target: target)
            NashFlowLine(source: flow.source, destination: flow.destination, tint: accent)
            secondary(flow.path.map { "\(flow.verb) \($0)" } ?? flow.verb)
        case .substitution:
            primary(Text("$( … )").font(.caption.monospaced()).foregroundStyle(accent))
            secondary("command substitution — a value the transcript never shows")
        case .pipe(let pipelineID, let fromIndex, let toIndex):
            let flow = NashPipeFlow(
                pipelineID: pipelineID, fromIndex: fromIndex, toIndex: toIndex, stages: pipeStages)
            NashFlowLine(source: flow.producer, destination: flow.consumer, tint: accent)
            secondary(pipeCaption(flow))
        case .fallback(let reason, let input):
            primary(Text("Re-execed the real bash").foregroundStyle(palette.attention))
            secondary(input.isEmpty ? reason : "\(reason) · \(input)")
        case .dropped(let count):
            primary(
                Text("\(count) event\(count == 1 ? "" : "s") dropped under back-pressure")
                    .foregroundStyle(palette.danger))
            secondary("nash's buffer filled faster than it could ship — some emissions are missing")
        }
    }

    @ViewBuilder
    private func commandContent(
        argv: [String], cwd: String, exitCode: Int, durationMs: Int?, pipeline: NashPipelineSlot?
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            // argv[0] carries the weight: it's what you scan a column of commands for.
            Text(argv.first ?? "")
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(exitCode == 0 ? AnyShapeStyle(.primary) : AnyShapeStyle(palette.danger))
            if argv.count > 1 {
                Text(argv.dropFirst().joined(separator: " "))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if exitCode != 0 {
                Text("exit \(exitCode)")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(palette.danger)
            }
            if let durationMs {
                Text(NashEventLog.formatDuration(durationMs))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        secondary(commandCaption(cwd: cwd, pipeline: pipeline))
    }

    private func commandCaption(cwd: String, pipeline: NashPipelineSlot?) -> String {
        let where_ = abbreviate(cwd)
        guard let pipeline else { return where_ }
        return "\(where_) · stage \(pipeline.index + 1) of \(pipeline.length)"
    }

    @ViewBuilder
    private func environmentContent(op: String, names: [String]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(op)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(.primary)
            // Wraps rather than truncating: `export A B C D` is a list, and a clipped list hides
            // exactly the name you might have wanted to see flagged.
            FlowLayout(spacing: 4) {
                ForEach(names, id: \.self) { name in
                    let sensitive = looksSensitive(name)
                    Text(name)
                        .font(.caption2.monospaced())
                        .foregroundStyle(sensitive ? palette.attention : .secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            (sensitive ? palette.attention : Color.secondary).opacity(0.12),
                            in: .rect(cornerRadius: 3))
                        .help(sensitive
                            ? "Credential-shaped name. nash reports names only, never values."
                            : "nash reports names only, never values.")
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func pipeCaption(_ flow: NashPipeFlow) -> String {
        var caption = "pipeline \(flow.pipelineID)"
        if let length = flow.length {
            caption += " · link \(flow.fromIndex + 1) of \(length - 1)"
        }
        if !flow.stagesResolved { caption += " · naming stages…" }
        return caption
    }

    // MARK: Building blocks

    private func primary(_ text: Text) -> some View {
        text.font(.caption).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func secondary(_ string: String) -> some View {
        Text(string)
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    /// Home-relative and shortened from the front — the tail of a path is the part that identifies
    /// it, and the panel is narrow.
    private func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // Only at a path boundary — otherwise `/Users/ada2/proj` would render as `~2/proj`.
        let underHome = path == home || path.hasPrefix(home + "/")
        var shortened = underHome ? "~" + path.dropFirst(home.count) : path
        let parts = shortened.split(separator: "/")
        if parts.count > 3 { shortened = "…/" + parts.suffix(2).joined(separator: "/") }
        return shortened
    }
}

// MARK: - Flow line

/// `source ──▸ destination` — the shape a redirect and a pipe link share, so the two read as one
/// idea (bytes moving between two named things) instead of two unrelated row formats.
struct NashFlowLine: View {
    let source: String
    let destination: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            end(source)
            Image(systemName: "arrow.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(tint)
            end(destination)
            Spacer(minLength: 0)
        }
    }

    /// Middle truncation: both ends of a command matter (`curl … | sh` — the verb and the target),
    /// and the sidebar is narrow enough that something has to give.
    private func end(_ text: String) -> some View {
        Text(text)
            .font(.caption.monospaced())
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

// MARK: - Payload inspector

/// The bytes nash intercepted, revealed in place: what crossed, how much of it we have, and the
/// content itself with line numbers so you can talk about "line 12".
private struct NashPayloadInspector: View {
    let event: NashEvent
    let preview: String
    let pipeStages: [Int: NashPipelineStage]
    let tint: Color

    /// Lines rendered before the row offers to show the rest. An expanded row's content is built
    /// eagerly (only the *rows* are lazy), so a 64 KB payload must not become 2000 `Text`s the
    /// moment someone clicks a chevron.
    private static let collapsedLineLimit = 24
    private static let hardLineLimit = 2000

    @State private var showingAllLines = false
    @State private var wraps = true

    private var lines: [Substring] { preview.split(separator: "\n", omittingEmptySubsequences: false) }

    private var visibleLines: ArraySlice<Substring> {
        let limit = showingAllLines ? Self.hardLineLimit : Self.collapsedLineLimit
        return lines.prefix(limit)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if case .pipe = event.details, !pipeStages.isEmpty { chain }
            header
            content
            footer
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.sidebar, in: .rect(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AppTheme.hairline, lineWidth: 1))
    }

    /// The whole pipeline, with this row's link marked — so a link opened in isolation still says
    /// what it sits between.
    @ViewBuilder
    private var chain: some View {
        if case .pipe(_, let fromIndex, _) = event.details {
            // `length` comes off the wire, so it bounds a view-building loop with a number the host
            // did not choose. Clamp to the stages actually reported: a corrupt batch claiming a
            // million stages must not build a million rows in this (non-lazy) stack.
            let reported = (pipeStages.keys.max() ?? 0) + 1
            let count = min(pipeStages.values.first?.length ?? reported, reported)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(0..<max(count, 0), id: \.self) { index in
                    HStack(spacing: 5) {
                        Text("\(index + 1)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(width: 12, alignment: .trailing)
                        Text(pipeStages[index]?.command ?? "stage \(index)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(pipeStages[index] == nil ? .tertiary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let stage = pipeStages[index], stage.exitCode != 0 {
                            Text("exit \(stage.exitCode)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 0)
                    }
                    // The gap after the producing stage is this link.
                    if index == fromIndex {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 8, weight: .bold))
                                .frame(width: 12)
                            Text(event.bytes.map(NashEventLog.formatBytes) ?? "")
                                .font(.caption2.monospacedDigit().weight(.medium))
                            Text("shown below")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .foregroundStyle(tint)
                    } else if index < count - 1 {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 8))
                            .foregroundStyle(.quaternary)
                            .frame(width: 12)
                    }
                }
                Divider().padding(.vertical, 2)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(headline)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if let hash = event.hash, !hash.isEmpty {
                Text(String(hash.prefix(8)))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .help("nash's FNV-1a hash of the captured bytes — rows with the same hash carried the same data")
            }
            Button {
                wraps.toggle()
            } label: {
                Image(systemName: wraps ? "text.alignleft" : "arrow.left.and.right")
                    .font(.system(size: 9))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tertiary)
            .help(wraps ? "Stop wrapping long lines" : "Wrap long lines")
            CopyButton(text: preview, help: "Copy the intercepted bytes", size: 9)
        }
    }

    private var headline: String {
        switch event.details {
        case .pipe: "Data that crossed this pipe"
        // nash prefixes the fd onto the operator for stderr (`2>`), so test the operator alone.
        case .redirect(let op, _, _): op.drop(while: \.isNumber).hasPrefix("<") ? "Data read in" : "Data written out"
        case .substitution: "Substituted value"
        default: "Captured data"
        }
    }

    @ViewBuilder
    private var content: some View {
        let body = VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(visibleLines.enumerated()), id: \.offset) { index, line in
                HStack(alignment: .top, spacing: 6) {
                    Text("\(index + 1)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.quaternary)
                        .frame(width: 20, alignment: .trailing)
                    Text(line.isEmpty ? " " : String(line))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(wraps ? nil : 1)
                        .fixedSize(horizontal: !wraps, vertical: false)
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        if wraps {
            body
        } else {
            ScrollView(.horizontal, showsIndicators: false) { body }
        }
    }

    @ViewBuilder
    private var footer: some View {
        let hidden = lines.count - visibleLines.count
        // What one more click would reveal, vs. what the hard cap keeps back regardless. Conflating
        // the two left a payload over `hardLineLimit` lines showing a dead "Show 0 more lines".
        let expandable = showingAllLines ? 0 : min(hidden, Self.hardLineLimit - visibleLines.count)
        if expandable > 0 {
            Button {
                showingAllLines = true
            } label: {
                Text("Show \(expandable) more line\(expandable == 1 ? "" : "s")")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(tint)
        }
        if hidden > expandable {
            Text("\(hidden - expandable) further line\(hidden - expandable == 1 ? "" : "s") not rendered — copy to get the whole payload.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if event.truncated {
            Text("nash captured only the first \(NashEventLog.formatBytes(preview.utf8.count)) of \(event.bytes.map(NashEventLog.formatBytes) ?? "this payload") — previews are capped at 64 KB (docs/NASH.md §5.4).")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Layout

/// Wraps its subviews onto as many lines as they need. Used for the variable-length list of
/// environment-variable names, where truncating could hide the one credential-shaped name worth
/// noticing.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0
        var rowHeight: CGFloat = 0
        var total: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                total += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        // The width actually used, never the whole proposal — an `.infinity` proposal would
        // otherwise be reported back as an infinite ideal size.
        return CGSize(width: min(proposal.width ?? x, x), height: total + rowHeight)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

extension NashEnvironment {
    var systemImage: String {
        switch kind {
        case .agent: "sparkles"
        case .host: "desktopcomputer"
        case .macVM: "macwindow"
        case .linuxVM: "display"
        case .container: "shippingbox"
        case .app: "hammer"
        }
    }
}

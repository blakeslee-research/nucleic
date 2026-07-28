import Foundation
import Observation
import NucleicProtocol

/// The execution environment whose nash process emitted an event.
///
/// `id` is stable within a session and backs the Nash Viewer's picker. `label` is deliberately
/// operator-facing: the session's primary process is always "Agent" even when that process itself
/// happens to be sandboxed in Nucleic's managed container.
public struct NashEnvironment: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case agent
        case host
        case macVM = "mac-vm"
        case linuxVM = "linux-vm"
        case container
        case app
    }

    public let kind: Kind
    public let id: String
    public let label: String

    public init(kind: Kind, id: String, label: String) {
        self.kind = kind
        self.id = id
        self.label = label
    }

    public static let agent = NashEnvironment(kind: .agent, id: "agent", label: "Agent")
    public static let host = NashEnvironment(kind: .host, id: "host", label: "Host")

    public static func macVM(name: String) -> NashEnvironment {
        NashEnvironment(kind: .macVM, id: "mac-vm:\(name)", label: "macOS VM")
    }

    public static func linuxVM(name: String) -> NashEnvironment {
        NashEnvironment(kind: .linuxVM, id: "linux-vm:\(name)", label: "Linux VM")
    }

    public static func container(name: String) -> NashEnvironment {
        NashEnvironment(kind: .container, id: "container:\(name)", label: name)
    }

    public static func app(origin: String, label: String = "App") -> NashEnvironment {
        NashEnvironment(kind: .app, id: "app:\(origin)", label: label)
    }

    /// Rebuild attribution supplied by nash's batch envelope. Unknown future kinds are ignored so
    /// an updated guest cannot make an older host reject otherwise-valid shell events.
    static func fromWire(kind: String?, id: String?, label: String?) -> NashEnvironment? {
        guard let rawKind = kind, let kind = Kind(rawValue: rawKind),
            let id, !id.isEmpty, let label, !label.isEmpty
        else { return nil }
        return NashEnvironment(kind: kind, id: id, label: label)
    }

    public var sortKey: String {
        let rank: Int = switch kind {
        case .agent: 0
        case .host: 1
        case .macVM: 2
        case .linuxVM: 3
        case .container: 4
        case .app: 5
        }
        return "\(rank)-\(label.lowercased())-\(id)"
    }
}

/// Where a command sat in the pipeline it ran as part of (`brush_core::gate::PipelineSlot`).
///
/// The `id` is shared with the `pipe` events for the same pipeline, which is what lets the viewer
/// name a link's producer and consumer (`curl … ▸ sh`) instead of showing bare stage indices.
public struct NashPipelineSlot: Sendable, Hashable {
    public let id: Int
    /// Zero-based position of this stage within the pipeline.
    public let index: Int
    /// How many stages the pipeline has.
    public let length: Int

    public init(id: Int, index: Int, length: Int) {
        self.id = id
        self.index = index
        self.length = length
    }
}

/// Identity of one pipeline invocation within a session.
///
/// nash's pipeline counter is **per shell process**, so two concurrent shells in the same session
/// both count from 1. The emitting shell is therefore part of the key — without it, one shell's
/// `a | b` would borrow another's stage names.
public struct NashPipelineKey: Sendable, Hashable {
    public let shellID: String
    public let pipelineID: Int

    public init(shellID: String, pipelineID: Int) {
        self.shellID = shellID
        self.pipelineID = pipelineID
    }
}

/// What nash saw running as one stage of a pipeline — the label a pipe row shows for the command
/// on either end of the link.
public struct NashPipelineStage: Sendable, Equatable {
    /// The stage's argv, joined (`grep -n .`).
    public let command: String
    public let exitCode: Int
    /// How many stages the pipeline has, as that stage reported it.
    public let length: Int

    public init(command: String, exitCode: Int, length: Int) {
        self.command = command
        self.exitCode = exitCode
        self.length = length
    }
}

/// One emission from the nash agent shell, flattened for display (docs/NASH.md §5).
///
/// `MCPApprovalServer.ShellReportCall.Kind` is the wire shape — an associated-value enum, one
/// payload per kind. This is its viewer projection, in two layers:
///
/// - ``details`` keeps the structured facts of each kind (a redirect's operator/fd/target, a pipe's
///   link indices, a command's argv and exit code), because the viewer draws a genuinely different
///   layout per kind — a redirect renders as a labelled flow, a pipe as a stage chain — and cannot
///   do that from a pre-formatted string.
/// - ``summary``/``detail`` are the *flat* projection of the same facts: one line each, identical
///   shape for every kind. They are what the panel searches and what a compact/accessible reading
///   falls back to, so the heterogeneous stream still filters as one list.
///
/// **Redaction**: previews are already bounded (64 KB) and redacted in-guest by `nash-observe`
/// before they ever reach the host, so nothing is re-redacted here. Everything else is structural.
public struct NashEvent: Identifiable, Sendable, Equatable {
    /// The emission kinds nash reports — the viewer's filter axis. Mirrors
    /// ``MCPApprovalServer/ShellReportCall/Kind`` one-for-one.
    public enum Kind: String, CaseIterable, Sendable {
        case exec
        case cd
        case export
        case redirect
        case cmdsub
        case pipe
        case fallback
        case dropped
        case policy

        /// How the filter menu groups the kinds. The split is what an operator is actually looking
        /// for: the data nash intercepted, the shell state it watched change, or a problem with the
        /// observation itself.
        public enum Group: String, CaseIterable, Sendable {
            case dataFlow
            case shell
            case problems

            public var label: String {
                switch self {
                case .dataFlow: "Data flow"
                case .shell: "Shell activity"
                case .problems: "Problems"
                }
            }
        }

        public var group: Group {
            switch self {
            case .redirect, .cmdsub, .pipe: .dataFlow
            case .exec, .cd, .export: .shell
            case .fallback, .dropped, .policy: .problems
            }
        }

        /// Full human label — the filter menu's wording. Deliberately not the wire spelling:
        /// "Cmdsub" is nash's term, "Substitution" is the operator's.
        public var label: String {
            switch self {
            case .exec: "Commands"
            case .cd: "Directory changes"
            case .export: "Variables"
            case .redirect: "Redirects"
            case .cmdsub: "Substitutions"
            case .pipe: "Pipes"
            case .fallback: "Bash fallbacks"
            case .dropped: "Dropped events"
            case .policy: "Shell policy"
            }
        }

        /// The row's compact tag. Lowercase and short so a column of them reads as a quiet gutter
        /// rather than eight shouting badges.
        public var badge: String {
            switch self {
            case .exec: "run"
            case .cd: "cd"
            case .export: "env"
            case .redirect: "file"
            case .cmdsub: "subst"
            case .pipe: "pipe"
            case .fallback: "bash"
            case .dropped: "lost"
            case .policy: "policy"
            }
        }

        /// Whether nash intercepted actual bytes for this kind — the kinds whose rows carry a
        /// payload worth opening.
        public var carriesPayload: Bool { group == .dataFlow }
    }

    /// The structured facts behind a row, one case per wire kind. The viewer renders each case with
    /// its own layout; ``NashEvent/summary`` is the same information flattened to one line.
    public enum Details: Sendable, Equatable {
        case command(argv: [String], cwd: String, exitCode: Int, durationMs: Int?, pipeline: NashPipelineSlot?)
        case directory(from: String, to: String)
        case environment(op: String, names: [String])
        /// `op` is the operator as written (`>`, `>>`, `<`, `2>`, `<<<`); `target` is nil for
        /// heredocs and here-strings, whose body has no path.
        case redirect(op: String, fd: Int, target: String?)
        case substitution
        /// `fromText`/`toText` are the stages either side of the link as written, rendered from the
        /// AST at spawn. Empty only for a batch from a nash that predates them, in which case the
        /// viewer falls back to the stage names it can derive from exec events.
        case pipe(pipelineID: Int, fromIndex: Int, toIndex: Int, fromText: String, toText: String)
        case fallback(reason: String, input: String)
        case dropped(count: Int)
        /// An operator lever nash saw (docs/NASH.md §4.3). `action` is `ignored` for one that came
        /// from the environment — the agent's own writable channel — and `honored` for one the
        /// trusted policy file set.
        case policy(lever: String, value: String, action: String, note: String)
    }

    /// Monotonic per-launch sequence — the stable row identity (`at` collides within a batch,
    /// since a nash batch of up to 200 events is decoded in one pass).
    public let seq: UInt64
    public let at: Date
    public let sessionID: SessionID
    public let environment: NashEnvironment
    /// The nash process that emitted this, from the batch envelope; empty when unreported. Scopes
    /// the per-process pipeline counter — see ``NashPipelineKey``.
    public let shellID: String
    public let kind: Kind
    /// The one-line statement of what nash observed (`git status` / `1> out.txt`).
    public let summary: String
    /// Optional structural second line (cwd, exit code, pipeline link).
    public let detail: String?
    /// The structured facts the viewer lays out per kind.
    public let details: Details
    /// The decoded, already-redacted preview of the data that crossed a redirect / command
    /// substitution / pipe. Nil for kinds that carry no payload, and for special files
    /// (`/dev/null`) where nash sends an empty preview.
    public let preview: String?
    /// Total bytes that crossed, for the data-flow kinds (nil otherwise).
    public let bytes: Int?
    /// True when `preview` is only the head of a larger payload.
    public let truncated: Bool
    /// nash's FNV-1a hash of the captured payload; nil when it sent none. Two rows with the same
    /// hash carried the same bytes — the cheap way to spot a payload repeating across a pipeline.
    public let hash: String?

    public var id: UInt64 { seq }

    /// The pipeline this row belongs to, for the two kinds that name one: a `pipe` link, and a
    /// command nash saw running as one of that pipeline's stages.
    public var pipelineKey: NashPipelineKey? {
        switch details {
        case .pipe(let pipelineID, _, _, _, _):
            NashPipelineKey(shellID: shellID, pipelineID: pipelineID)
        case .command(_, _, _, _, .some(let slot)):
            NashPipelineKey(shellID: shellID, pipelineID: slot.id)
        default:
            nil
        }
    }

    public init(
        seq: UInt64, at: Date, sessionID: SessionID, environment: NashEnvironment = .agent,
        shellID: String = "", kind: Kind, summary: String,
        detail: String? = nil, details: Details, preview: String? = nil, bytes: Int? = nil,
        truncated: Bool = false, hash: String? = nil
    ) {
        self.seq = seq
        self.at = at
        self.sessionID = sessionID
        self.environment = environment
        self.shellID = shellID
        self.kind = kind
        self.summary = summary
        self.detail = detail
        self.details = details
        self.preview = preview
        self.bytes = bytes
        self.truncated = truncated
        self.hash = hash
    }
}

/// The in-memory log of everything nash emitted, per session — what the Nash Viewer panel renders.
///
/// Kept **per session** rather than as one global ring so a chatty session can never evict another
/// session's history: the panel's promise is "all emissions from nash for *this* session", and a
/// shared ring would quietly break it. Each session gets its own oldest-first buffer trimmed to
/// `capacity`; lifetime per-kind totals survive the trim so the header stays honest about what
/// scrolled away.
///
/// In-memory by design — a live debugging surface, not durable telemetry. The durable analogue is
/// the `CMDTRACE` unified-logging trail `AppStore.observeShellEvent` writes for every kind.
/// `@MainActor` alongside `AppStore`, whose shell-event path already runs there, so recording is a
/// plain synchronous call with no ordering races.
@MainActor
@Observable
public final class NashEventLog {
    /// Oldest-first events per session, each trimmed to `capacity` (the viewer renders newest last).
    public private(set) var eventsBySession: [SessionID: [NashEvent]] = [:]
    /// Lifetime counts per session per kind, unaffected by trimming or `clear`.
    public private(set) var totalsBySession: [SessionID: [NashEvent.Kind: Int]] = [:]
    /// Emitters seen during this session, unaffected by ring trimming or `clear`, so an otherwise
    /// quiet VM/container remains selectable after a burst of agent events rolls its rows away.
    public private(set) var environmentsBySession: [SessionID: Set<NashEnvironment>] = [:]
    /// Max retained events per session.
    public let capacity: Int
    /// Max pipelines per session kept in the stage index.
    public let pipelineCapacity: Int

    /// Stage commands per pipeline, built from the exec events nash stamped with a pipeline slot.
    ///
    /// Kept outside the event ring, and outside `clear`, on purpose: a pipe row's whole value is
    /// naming the commands either side of the link, and the exec events that name them are trimmed
    /// on the same schedule as the pipe rows themselves. Bounded separately by `pipelineCapacity`,
    /// evicting whole pipelines oldest-first.
    private var pipelines: [SessionID: PipelineIndex] = [:]

    /// One session's pipeline→stage map plus the insertion order that drives eviction.
    private struct PipelineIndex {
        var stages: [NashPipelineKey: [Int: NashPipelineStage]] = [:]
        var order: [NashPipelineKey] = []

        /// First writer per stage wins. A stage that is a compound command (`{ a; b; } | c`) reports
        /// one exec per command inside it — all genuinely part of that stage — and the first is the
        /// one the stage opened with. (Command substitutions inside a stage are *not* among them:
        /// they run during expansion, before the stage's own command, and nash deliberately does
        /// not stamp them — see `invoke_command_in_subshell_and_get_output`.)
        mutating func insert(_ stage: NashPipelineStage, at index: Int, key: NashPipelineKey, capacity: Int) {
            if stages[key] == nil {
                stages[key] = [:]
                order.append(key)
                if order.count > capacity {
                    stages.removeValue(forKey: order.removeFirst())
                }
            }
            if stages[key]?[index] == nil { stages[key]?[index] = stage }
        }
    }

    private var nextSeq: UInt64 = 1

    public init(capacity: Int = 1000, pipelineCapacity: Int = 256) {
        self.capacity = max(1, capacity)
        self.pipelineCapacity = max(1, pipelineCapacity)
    }

    /// This session's retained emissions, oldest first.
    public func events(for sessionID: SessionID) -> [NashEvent] {
        eventsBySession[sessionID] ?? []
    }

    /// Environments that have emitted during this session, in picker order.
    public func environments(for sessionID: SessionID) -> [NashEnvironment] {
        Array(environmentsBySession[sessionID] ?? []).sorted { $0.sortKey < $1.sortKey }
    }

    /// How many emissions of `kind` this session has produced since launch, including trimmed ones.
    public func total(for sessionID: SessionID, kind: NashEvent.Kind) -> Int {
        totalsBySession[sessionID]?[kind] ?? 0
    }

    /// Total emissions this session has produced since launch, including trimmed ones.
    public func total(for sessionID: SessionID) -> Int {
        totalsBySession[sessionID]?.values.reduce(0, +) ?? 0
    }

    /// The commands nash saw running as each stage of `pipeline`, keyed by stage index.
    ///
    /// Empty until the stages exit — a link is reported by its tee the moment the producer closes,
    /// which can beat the producer's own exec event to the host. The viewer therefore has to render
    /// a pipe row that names no stages yet, and let it fill in.
    public func stages(for sessionID: SessionID, pipeline: NashPipelineKey) -> [Int: NashPipelineStage] {
        pipelines[sessionID]?.stages[pipeline] ?? [:]
    }

    /// Record one emission, projecting the wire `Kind` onto the flat row shape.
    @discardableResult
    public func record(
        sessionID: SessionID, call: MCPApprovalServer.ShellReportCall,
        environment: NashEnvironment? = nil, at: Date = Date()
    ) -> NashEvent {
        let event = Self.project(
            seq: nextSeq, at: at, sessionID: sessionID,
            environment: environment ?? call.environment ?? .agent, shellID: call.shellID ?? "",
            kind: call.kind)
        nextSeq += 1
        if case .command(let argv, _, let exitCode, _, .some(let slot)) = event.details,
            let key = event.pipelineKey
        {
            pipelines[sessionID, default: PipelineIndex()].insert(
                NashPipelineStage(
                    command: argv.joined(separator: " "), exitCode: exitCode, length: slot.length),
                at: slot.index, key: key, capacity: pipelineCapacity)
        }
        var bucket = eventsBySession[sessionID] ?? []
        bucket.append(event)
        if bucket.count > capacity {
            bucket.removeFirst(bucket.count - capacity)
        }
        eventsBySession[sessionID] = bucket
        totalsBySession[sessionID, default: [:]][event.kind, default: 0] += 1
        environmentsBySession[sessionID, default: []].insert(event.environment)
        return event
    }

    /// Drop this session's retained rows (lifetime totals stay — they count what happened).
    public func clear(sessionID: SessionID) {
        eventsBySession[sessionID] = []
    }

    /// Forget a session entirely (it closed / was deleted).
    public func forget(sessionID: SessionID) {
        eventsBySession.removeValue(forKey: sessionID)
        totalsBySession.removeValue(forKey: sessionID)
        environmentsBySession.removeValue(forKey: sessionID)
        pipelines.removeValue(forKey: sessionID)
    }

    // MARK: - Projection
    //
    // Pure and `nonisolated` — the projection touches no instance state, so it stays testable
    // (and callable) without hopping to the main actor.

    nonisolated static func project(
        seq: UInt64, at: Date, sessionID: SessionID, environment: NashEnvironment = .agent,
        shellID: String = "", kind: MCPApprovalServer.ShellReportCall.Kind
    ) -> NashEvent {
        func event(
            _ k: NashEvent.Kind, _ summary: String, detail: String? = nil,
            details: NashEvent.Details, preview: String? = nil,
            bytes: Int? = nil, truncated: Bool = false, hash: String = ""
        ) -> NashEvent {
            NashEvent(
                seq: seq, at: at, sessionID: sessionID, environment: environment, shellID: shellID,
                kind: k, summary: summary, detail: detail, details: details, preview: preview,
                bytes: bytes, truncated: truncated, hash: hash.isEmpty ? nil : hash)
        }

        switch kind {
        case .exec(let argv, let cwd, let exitCode, let durationMs, let pipeline):
            var detail = "in \(cwd)"
            if exitCode != 0 { detail += " · exit \(exitCode)" }
            if let ms = durationMs { detail += " · \(formatDuration(ms))" }
            return event(
                .exec, argv.joined(separator: " "), detail: detail,
                details: .command(
                    argv: argv, cwd: cwd, exitCode: exitCode, durationMs: durationMs,
                    pipeline: pipeline))
        case .cd(let from, let to):
            return event(.cd, "cd \(to)", detail: "from \(from)", details: .directory(from: from, to: to))
        case .export(let op, let names):
            // Names only — nash never reports values (docs/NASH.md §5.4).
            return event(
                .export, "\(op) \(names.joined(separator: " "))",
                details: .environment(op: op, names: names))
        case .redirect(let op, let fd, let target, let bytes, let truncated, let hash, let previewB64):
            // nash already prefixes the fd onto the operator for stderr (`2>`), so composing the two
            // naively printed `22> err.log` — and this string is what search and Copy hand back.
            return event(
                .redirect, "\(fd)\(op.drop(while: \.isNumber)) \(target ?? "(inline)")",
                detail: formatBytes(bytes),
                details: .redirect(op: op, fd: fd, target: target),
                preview: decode(previewB64), bytes: bytes, truncated: truncated, hash: hash)
        case .cmdsub(let bytes, let truncated, let hash, let previewB64):
            return event(
                .cmdsub, "$(…) → \(formatBytes(bytes))", details: .substitution,
                preview: decode(previewB64), bytes: bytes, truncated: truncated, hash: hash)
        case .pipe(
            let pipelineID, let fromIndex, let toIndex, let fromText, let toText, let bytes,
            let truncated, let hash, let previewB64):
            // Name the ends when nash sent them — `curl … | sh` is the line worth searching and
            // pasting. Falling back to 1-based stage numbers, matching the viewer's "stage 2 of 3":
            // nash's own indices are 0-based, but a row and its copied text disagreeing about which
            // stage is which is worse than either convention alone.
            let producer = fromText.isEmpty ? "stage \(fromIndex + 1)" : fromText
            let consumer = toText.isEmpty ? "stage \(toIndex + 1)" : toText
            return event(
                .pipe, "\(producer) | \(consumer) → \(formatBytes(bytes))",
                detail: "pipeline \(pipelineID)",
                details: .pipe(
                    pipelineID: pipelineID, fromIndex: fromIndex, toIndex: toIndex,
                    fromText: fromText, toText: toText),
                preview: decode(previewB64), bytes: bytes, truncated: truncated, hash: hash)
        case .fallback(let reason, let input):
            return event(
                .fallback, "re-execed bash: \(reason)", detail: input.isEmpty ? nil : input,
                details: .fallback(reason: reason, input: input))
        case .dropped(let count):
            return event(
                .dropped, "dropped \(count) event\(count == 1 ? "" : "s") under back-pressure",
                details: .dropped(count: count))
        case .policy(let lever, let value, let action, let note):
            // The summary leads with the verb because that is the fact an operator scanning the
            // feed needs: "ignored NUCLEIC_NASH_DISABLE=1" is a command that tried to switch its
            // own observation off, and it should read that way at a glance.
            let assignment = value.isEmpty ? lever : "\(lever)=\(value)"
            return event(
                .policy, "\(action) \(assignment)", detail: note.isEmpty ? nil : note,
                details: .policy(lever: lever, value: value, action: action, note: note))
        }
    }

    /// nash sends previews base64-encoded so arbitrary bytes survive JSON. Non-UTF-8 payloads
    /// (a binary redirect) decode to nil rather than mojibake — the row still shows the byte count.
    nonisolated private static func decode(_ base64: String) -> String? {
        guard !base64.isEmpty, let data = Data(base64Encoded: base64),
            let text = String(data: data, encoding: .utf8), !text.isEmpty
        else { return nil }
        return text
    }

    /// Shared with the Nash Viewer so a row's inline byte count and its payload inspector's header
    /// never disagree about how the same number reads.
    public nonisolated static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }

    public nonisolated static func formatDuration(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.1fs", Double(ms) / 1000)
    }
}

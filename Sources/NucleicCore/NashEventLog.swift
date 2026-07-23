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

/// One emission from the nash agent shell, flattened for display (docs/NASH.md §5).
///
/// `MCPApprovalServer.ShellReportCall.Kind` is the wire shape — an associated-value enum, one
/// payload per kind. This is its viewer projection: every kind reduced to the same row shape
/// (a one-line `summary`, an optional structural `detail`, an optional decoded `preview`), so the
/// Nash Viewer can render a heterogeneous stream as one list and filter it on `kind`.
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

        /// Short human label for the filter menu and the row badge.
        public var label: String {
            switch self {
            case .exec: "Exec"
            case .cd: "Cd"
            case .export: "Export"
            case .redirect: "Redirect"
            case .cmdsub: "Cmdsub"
            case .pipe: "Pipe"
            case .fallback: "Fallback"
            case .dropped: "Dropped"
            }
        }
    }

    /// Monotonic per-launch sequence — the stable row identity (`at` collides within a batch,
    /// since a nash batch of up to 200 events is decoded in one pass).
    public let seq: UInt64
    public let at: Date
    public let sessionID: SessionID
    public let environment: NashEnvironment
    public let kind: Kind
    /// The one-line statement of what nash observed (`git status` / `> out.txt (1.2 KB)`).
    public let summary: String
    /// Optional structural second line (cwd, exit code, content hash, pipeline link).
    public let detail: String?
    /// The decoded, already-redacted preview of the data that crossed a redirect / command
    /// substitution / pipe. Nil for kinds that carry no payload, and for special files
    /// (`/dev/null`) where nash sends an empty preview.
    public let preview: String?
    /// Total bytes that crossed, for the data-flow kinds (nil otherwise).
    public let bytes: Int?
    /// True when `preview` is only the head of a larger payload.
    public let truncated: Bool

    public var id: UInt64 { seq }

    public init(
        seq: UInt64, at: Date, sessionID: SessionID, environment: NashEnvironment = .agent,
        kind: Kind, summary: String,
        detail: String? = nil, preview: String? = nil, bytes: Int? = nil, truncated: Bool = false
    ) {
        self.seq = seq
        self.at = at
        self.sessionID = sessionID
        self.environment = environment
        self.kind = kind
        self.summary = summary
        self.detail = detail
        self.preview = preview
        self.bytes = bytes
        self.truncated = truncated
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

    private var nextSeq: UInt64 = 1

    public init(capacity: Int = 1000) {
        self.capacity = max(1, capacity)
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

    /// Record one emission, projecting the wire `Kind` onto the flat row shape.
    @discardableResult
    public func record(
        sessionID: SessionID, call: MCPApprovalServer.ShellReportCall,
        environment: NashEnvironment? = nil, at: Date = Date()
    ) -> NashEvent {
        let event = Self.project(
            seq: nextSeq, at: at, sessionID: sessionID,
            environment: environment ?? call.environment ?? .agent, kind: call.kind)
        nextSeq += 1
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
    }

    // MARK: - Projection
    //
    // Pure and `nonisolated` — the projection touches no instance state, so it stays testable
    // (and callable) without hopping to the main actor.

    nonisolated static func project(
        seq: UInt64, at: Date, sessionID: SessionID, environment: NashEnvironment = .agent,
        kind: MCPApprovalServer.ShellReportCall.Kind
    ) -> NashEvent {
        func event(
            _ k: NashEvent.Kind, _ summary: String, detail: String? = nil, preview: String? = nil,
            bytes: Int? = nil, truncated: Bool = false
        ) -> NashEvent {
            NashEvent(
                seq: seq, at: at, sessionID: sessionID, environment: environment, kind: k,
                summary: summary, detail: detail, preview: preview, bytes: bytes,
                truncated: truncated)
        }

        switch kind {
        case .exec(let argv, let cwd, let exitCode, let durationMs):
            var detail = "in \(cwd)"
            if exitCode != 0 { detail += " · exit \(exitCode)" }
            if let ms = durationMs { detail += " · \(formatDuration(ms))" }
            return event(.exec, argv.joined(separator: " "), detail: detail)
        case .cd(let from, let to):
            return event(.cd, "cd \(to)", detail: "from \(from)")
        case .export(let op, let names):
            // Names only — nash never reports values (docs/NASH.md §5.4).
            return event(.export, "\(op) \(names.joined(separator: " "))")
        case .redirect(let op, let fd, let target, let bytes, let truncated, let hash, let previewB64):
            return event(
                .redirect, "\(fd)\(op) \(target ?? "(inline)")",
                detail: "\(formatBytes(bytes)) · \(shortHash(hash))",
                preview: decode(previewB64), bytes: bytes, truncated: truncated)
        case .cmdsub(let bytes, let truncated, let hash, let previewB64):
            return event(
                .cmdsub, "$(…) → \(formatBytes(bytes))", detail: shortHash(hash),
                preview: decode(previewB64), bytes: bytes, truncated: truncated)
        case .pipe(let pipelineID, let fromIndex, let toIndex, let bytes, let truncated, let hash, let previewB64):
            return event(
                .pipe, "stage \(fromIndex) | stage \(toIndex) → \(formatBytes(bytes))",
                detail: "pipeline \(pipelineID) · \(shortHash(hash))",
                preview: decode(previewB64), bytes: bytes, truncated: truncated)
        case .fallback(let reason, let input):
            return event(.fallback, "re-execed bash: \(reason)", detail: input.isEmpty ? nil : input)
        case .dropped(let count):
            return event(.dropped, "dropped \(count) event\(count == 1 ? "" : "s") under back-pressure")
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

    nonisolated private static func shortHash(_ hash: String) -> String {
        hash.isEmpty ? "no hash" : String(hash.prefix(12))
    }

    nonisolated static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
    }

    nonisolated static func formatDuration(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.1fs", Double(ms) / 1000)
    }
}

import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import HydrangeaNode

/// What the shell live view reads: the session's rows, oldest first, with their environments,
/// lifetime totals and pipeline stages, and a change feed. ``HydrashellEventLog`` (the ring) is
/// one; ``ShellViewTraceSource`` (the node's trace, hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §4.1)
/// is the other. `launchID` is the epoch a viewer's `seq`s are an identity within.
@MainActor
protocol ShellViewSource: AnyObject {
    var launchID: String { get }
    func events(for sessionID: SessionID) -> [HydrashellEvent]
    func environments(for sessionID: SessionID) -> [HydrashellEnvironment]
    func total(for sessionID: SessionID, kind: HydrashellEvent.Kind) -> Int
    func stages(
        for sessionID: SessionID, pipeline: HydrashellPipelineKey
    ) -> [Int: HydrashellPipelineStage]
    @discardableResult
    func addObserver(
        for sessionID: SessionID, _ handler: @escaping @MainActor (HydrashellEventLog.Change) -> Void
    ) -> UUID
    func removeObserver(_ token: UUID, for sessionID: SessionID)
}

extension HydrashellEventLog: ShellViewSource {}

/// Streams one session's hydrashell log as `com.nucleic.view.shell` (docs/REMOTE_LIVE_VIEWS.md
/// §6.1): a `replace` snapshot of the newest tail, then `append` deltas of exactly the rows that
/// landed.
///
/// Rows are never sent one at a time. A burst from the agent (hydrashell batches up to 200 events,
/// and a `find | xargs` can produce thousands a second) collects in a coalescing window sized to
/// the path — the node's own frame coalescing only helps frames that are already built, and every
/// one of those costs an encode. A running command and its completion inside one window collapse
/// to the finished row. When the window outgrows its cap the oldest rows are dropped into a
/// ``ShellViewGap`` rather than buffered without bound; the viewer says so and can resync.
///
/// Encoding and deflate run off the main actor, chained so frames reach the sink in the order
/// they were built: a snapshot's intern tables must land before the deltas that index into them.
///
/// The rows come from a ``ShellViewSource``: the trace's tail while the node records the session
/// (``ShellViewTraceSource``), the ring otherwise. Everything past the source is the same code, so
/// a view on the ring is exactly what it was before the trace existed.
@MainActor
final class ShellViewProducer: HydrangeaLiveViewProducer {
    /// Most rows one window holds before the oldest are dropped into a gap.
    static let maxPendingRows = 500
    /// A relayed view's ceiling on what it asked for: the relay is metered and shared, and a
    /// phone-sized tail is what fits its budget in about a second.
    static let relayedTail = ShellViewParams.phoneTail
    static let relayedPreviewHead = ShellViewParams.defaultPreviewHead

    private let log: any ShellViewSource
    private let sessionID: SessionID
    private let sink: HydrangeaLiveViewSink
    /// The log's launch: `seq` is only an identity within it, so a viewer holding rows from
    /// another launch must discard them rather than merge by `seq`.
    let epoch: String
    private var params: ShellViewParams
    private var path: LiveViewPath
    private var paused: Bool
    private var observer: UUID?
    private var cancelled = false

    /// The intern tables as the viewer holds them since the last snapshot, keyed by environment
    /// id and shell id. Indices only grow between snapshots.
    private var environmentIndex: [String: Int] = [:]
    private var shellIndex: [String: Int] = [:]
    private var sentTotals: [String: Int] = [:]

    /// The coalescing window: rows by `seq`, in the order each `seq` first landed.
    private var pendingOrder: [UInt64] = []
    private var pending: [UInt64: HydrashellEvent] = [:]
    private var totalsDirty = false
    private var gap: ShellViewGap?
    /// The viewer's copy can't be patched: the log reset, or changes landed while paused.
    private var needsSnapshot = false
    private var flushTask: Task<Void, Never>?
    private var creditTask: Task<Void, Never>?
    private var emitChain: Task<Void, Never>?

    init(
        source: any ShellViewSource, sessionID: SessionID, sink: HydrangeaLiveViewSink,
        params: ShellViewParams, path: LiveViewPath, paused: Bool
    ) {
        self.log = source
        self.sessionID = sessionID
        self.sink = sink
        self.epoch = source.launchID
        self.params = params
        self.path = path
        self.paused = paused
        self.needsSnapshot = true
    }

    /// A view on the ring.
    convenience init(
        log: HydrashellEventLog, sessionID: SessionID, sink: HydrangeaLiveViewSink,
        params: ShellViewParams, path: LiveViewPath, paused: Bool
    ) {
        self.init(
            source: log, sessionID: sessionID, sink: sink, params: params, path: path,
            paused: paused)
    }

    /// Subscribe to the log and, unless opened as a prefetch, send the first snapshot. A resume
    /// position is deliberately ignored: the log keeps no history of what it sent, and a tail
    /// snapshot is cheaper than the bookkeeping that would avoid one.
    func start() {
        observer = log.addObserver(for: sessionID) { [weak self] change in
            self?.observe(change)
        }
        if !paused { sendSnapshot() }
    }

    // MARK: HydrangeaLiveViewProducer

    func update(params json: JSONValue) async {
        let next = ShellViewParams(json: json)
        guard next != params else { return }
        params = next
        requestSnapshot()
    }

    func setPaused(_ paused: Bool) async {
        guard paused != self.paused else { return }
        self.paused = paused
        if paused {
            flushTask?.cancel()
            flushTask = nil
        } else if needsSnapshot || !pendingOrder.isEmpty || totalsDirty || gap != nil {
            // Whatever landed while paused was not collected; only a snapshot is whole.
            requestSnapshot()
        }
    }

    func resync() async { requestSnapshot() }

    func pathChanged(_ path: LiveViewPath) async {
        let tierChanged = (path.pathClass == .relayed) != (self.path.pathClass == .relayed)
        self.path = path
        // Leaving the relay raises the tail and preview ceilings; entering it lowers them.
        if tierChanged { requestSnapshot() }
    }

    func cancel() async { tearDown() }

    // MARK: Collecting

    private func observe(_ change: HydrashellEventLog.Change) {
        guard !cancelled else { return }
        switch change {
        case .reset:
            needsSnapshot = true
        case .upserted(let events):
            totalsDirty = true
            // Paused or already owing a snapshot: the snapshot reads the log, so collecting rows
            // for it would only be discarded.
            guard !paused, !needsSnapshot else {
                if paused { needsSnapshot = true }
                return
            }
            for event in events where matches(event) {
                if pending.updateValue(event, forKey: event.seq) == nil {
                    pendingOrder.append(event.seq)
                }
            }
            trimPending()
        }
        scheduleFlush()
    }

    private func matches(_ event: HydrashellEvent) -> Bool {
        if let environment = params.environment,
            event.environment.id != environment.id
                || event.environment.kind.rawValue != environment.kind
        {
            return false
        }
        if let kinds = params.kinds, !kinds.contains(event.kind.rawValue) { return false }
        return true
    }

    private func trimPending() {
        let excess = pendingOrder.count - Self.maxPendingRows
        guard excess > 0 else { return }
        let dropped = pendingOrder.prefix(excess)
        for seq in dropped { pending.removeValue(forKey: seq) }
        pendingOrder.removeFirst(excess)
        let lo = dropped.min() ?? 0
        let hi = dropped.max() ?? 0
        if let prior = gap {
            gap = ShellViewGap(
                count: prior.count + excess, fromSeq: min(prior.fromSeq, lo),
                toSeq: max(prior.toSeq, hi))
        } else {
            gap = ShellViewGap(count: excess, fromSeq: lo, toSeq: hi)
        }
    }

    private var window: Duration {
        switch path.pathClass {
        case .relayed: .milliseconds(400)
        case .local: path.budgetBytesPerSecond == nil ? .milliseconds(100) : .milliseconds(200)
        }
    }

    private func requestSnapshot() {
        needsSnapshot = true
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard !cancelled, !paused, flushTask == nil else { return }
        let window = window
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard let self, !Task.isCancelled else { return }
            self.flushTask = nil
            self.flush()
        }
    }

    // MARK: Emitting

    private func flush() {
        guard !cancelled, !paused else { return }
        // A congested view would only queue the frame; keep collecting instead, so the next
        // frame carries everything that landed meanwhile.
        if sink.isCongested {
            awaitCredit()
            return
        }
        if needsSnapshot {
            sendSnapshot()
            return
        }
        var newEnvironments: [ShellViewEnvironment] = []
        var newShells: [String] = []
        var upserts: [ShellViewRow] = []
        upserts.reserveCapacity(pendingOrder.count)
        for seq in pendingOrder {
            guard let event = pending[seq] else { continue }
            upserts.append(row(for: event, newEnvironments: &newEnvironments, newShells: &newShells))
        }
        var delta = ShellViewDelta(
            newEnvironments: newEnvironments, newShells: newShells, upserts: upserts)
        pendingOrder.removeAll(keepingCapacity: true)
        pending.removeAll(keepingCapacity: true)
        if totalsDirty {
            totalsDirty = false
            let totals = currentTotals()
            if totals != sentTotals {
                sentTotals = totals
                delta.totals = totals
            }
        }
        delta.gap = gap
        gap = nil
        guard !delta.upserts.isEmpty || delta.totals != nil || delta.gap != nil else { return }
        let frame = delta
        let deflate = params.deflate
        enqueue(mode: .append) {
            try? LiveViewBlobCodec.pack(frame, kind: ShellViewDelta.kind, deflate: deflate)
        }
    }

    private func awaitCredit() {
        guard creditTask == nil else { return }
        let sink = sink
        creditTask = Task { [weak self] in
            await sink.waitForCredit()
            guard let self else { return }
            self.creditTask = nil
            self.flush()
        }
    }

    private func sendSnapshot() {
        needsSnapshot = false
        totalsDirty = false
        pendingOrder.removeAll()
        pending.removeAll()
        gap = nil
        environmentIndex.removeAll()
        shellIndex.removeAll()

        let relayed = path.pathClass == .relayed
        let tail = relayed ? min(params.tail, Self.relayedTail) : params.tail
        var snapshot = ShellViewSnapshot()
        // Every emitter the session has seen, not just the tail's, so a quiet VM stays pickable.
        for environment in log.environments(for: sessionID) {
            _ = intern(environment, into: &snapshot.environments)
        }
        let events = log.events(for: sessionID).filter(matches).suffix(tail)
        // An emitter only a row names (it landed after the environment set was read) interns
        // after the known ones, so indices still match table order.
        var lateEnvironments: [ShellViewEnvironment] = []
        var shells: [String] = []
        var rows: [ShellViewRow] = []
        rows.reserveCapacity(events.count)
        for event in events {
            rows.append(row(for: event, newEnvironments: &lateEnvironments, newShells: &shells))
        }
        snapshot.environments += lateEnvironments
        snapshot.shells = shells
        snapshot.rows = rows
        snapshot.totals = currentTotals()
        sentTotals = snapshot.totals
        snapshot.stages = stages(for: events)

        let frame = snapshot
        let deflate = params.deflate
        enqueue(mode: .replace) {
            // Halve the tail until the frame fits. Only a pathological run of maximal previews
            // gets here; the viewer still gets the newest rows.
            var fitted = frame
            while true {
                guard let packed = try? LiveViewBlobCodec.pack(
                    fitted, kind: ShellViewSnapshot.kind, deflate: deflate)
                else { return nil }
                if packed.blob.count <= LiveViewLimits.maxFrameBlobBytes || fitted.rows.count <= 1 {
                    return packed
                }
                fitted.rows.removeFirst(fitted.rows.count / 2)
            }
        }
    }

    /// Queue a frame's encode behind every earlier one, off the main actor.
    private func enqueue(
        mode: LiveViewFrameMode,
        _ encode: @escaping @Sendable () -> (body: JSONValue, blob: Data)?
    ) {
        let previous = emitChain
        let sink = sink
        let epoch = epoch
        emitChain = Task.detached(priority: .utility) {
            await previous?.value
            guard sink.isOpen, let frame = encode() else { return }
            sink.emit(epoch: epoch, mode: mode, body: frame.body, blob: frame.blob)
        }
    }

    // MARK: Projection

    private func row(
        for event: HydrashellEvent, newEnvironments: inout [ShellViewEnvironment],
        newShells: inout [String]
    ) -> ShellViewRow {
        let relayed = path.pathClass == .relayed
        let limit = relayed ? min(params.previewHead, Self.relayedPreviewHead) : params.previewHead
        let head = ShellViewRow.head(of: event.preview, limit: limit)
        return ShellViewRow(
            seq: event.seq,
            atMs: Int64((event.at.timeIntervalSince1970 * 1000).rounded()),
            environment: intern(event.environment, into: &newEnvironments),
            shell: intern(shell: event.shellID, into: &newShells),
            kind: event.kind.rawValue, summary: event.summary, detail: event.detail,
            details: ShellViewDetails(event.details), previewHead: head.head,
            previewMore: head.more, bytes: event.bytes, truncated: event.truncated,
            hash: event.hash, isRunning: event.isRunning)
    }

    private func intern(
        _ environment: HydrashellEnvironment, into table: inout [ShellViewEnvironment]
    ) -> Int {
        if let index = environmentIndex[environment.id] { return index }
        let index = environmentIndex.count
        environmentIndex[environment.id] = index
        table.append(
            ShellViewEnvironment(
                kind: environment.kind.rawValue, id: environment.id, label: environment.label))
        return index
    }

    private func intern(shell: String, into table: inout [String]) -> Int {
        if let index = shellIndex[shell] { return index }
        let index = shellIndex.count
        shellIndex[shell] = index
        table.append(shell)
        return index
    }

    private func currentTotals() -> [String: Int] {
        var totals: [String: Int] = [:]
        for kind in HydrashellEvent.Kind.allCases {
            let count = log.total(for: sessionID, kind: kind)
            if count > 0 { totals[kind.rawValue] = count }
        }
        return totals
    }

    /// The stage names behind the snapshot's pipe rows. The exec rows that name them are often
    /// already out of the tail; later pipes the viewer names from the exec rows it receives.
    private func stages(for events: some Collection<HydrashellEvent>) -> [ShellViewStage] {
        var seen: Set<HydrashellPipelineKey> = []
        var stages: [ShellViewStage] = []
        for event in events where event.kind == .pipe {
            guard let key = event.pipelineKey, seen.insert(key).inserted,
                let shell = shellIndex[key.shellID]
            else { continue }
            for (index, stage) in log.stages(for: sessionID, pipeline: key).sorted(by: { $0.key < $1.key }) {
                stages.append(
                    ShellViewStage(
                        shell: shell, pipelineID: key.pipelineID, index: index,
                        command: stage.command, exitCode: stage.exitCode, length: stage.length))
            }
        }
        return stages
    }

    private func tearDown() {
        guard !cancelled else { return }
        cancelled = true
        if let observer { log.removeObserver(observer, for: sessionID) }
        observer = nil
        flushTask?.cancel()
        creditTask?.cancel()
        flushTask = nil
        creditTask = nil
        pending.removeAll()
        pendingOrder.removeAll()
    }
}

/// `com.nucleic.view.shell-payload`: one row's whole preview, fetched when the viewer expands it.
/// Emits in open and finishes, so there is nothing to hold.
final class ShellPayloadProducer: HydrangeaLiveViewProducer {
    func resync() async {}
    func cancel() async {}

    /// Emit the row's preview and finish, or throw `.notFound` for a row this launch no longer
    /// holds — including every row of a different launch, whose `seq` means nothing here. A row a
    /// trace-sourced view sent is read from that view's source, which its epoch names.
    @MainActor
    static func open(
        log: HydrashellEventLog, sessionID: SessionID, params: ShellPayloadParams,
        sink: HydrangeaLiveViewSink
    ) throws -> ShellPayloadProducer {
        let source: any ShellViewSource = ShellViewTraceSource.open(epoch: params.epoch) ?? log
        guard params.epoch == source.launchID,
            let event = source.events(for: sessionID).last(where: { $0.seq == params.seq }),
            let preview = event.preview
        else { throw LiveViewTerminated(reason: .notFound) }
        let packed = LiveViewBlobCodec.pack(
            bytes: Data(preview.utf8), kind: ShellPayloadParams.kind, deflate: params.deflate)
        sink.emit(epoch: source.launchID, mode: .replace, body: packed.body, blob: packed.blob)
        sink.finish(.complete)
        return ShellPayloadProducer()
    }
}

extension ShellViewDetails {
    init(_ details: HydrashellEvent.Details) {
        switch details {
        case .command(let argv, let cwd, let exitCode, let durationMs, let pipeline):
            self = .command(
                argv: argv, cwd: cwd, exitCode: exitCode, durationMs: durationMs,
                pipeline: pipeline.map {
                    ShellViewPipelineSlot(id: $0.id, index: $0.index, length: $0.length)
                })
        case .directory(let from, let to):
            self = .directory(from: from, to: to)
        case .environment(let op, let names):
            self = .environment(op: op, names: names)
        case .redirect(let op, let fd, let target):
            self = .redirect(op: op, fd: fd, target: target)
        case .substitution:
            self = .substitution
        case .pipe(let pipelineID, let fromIndex, let toIndex, let fromText, let toText):
            self = .pipe(
                pipelineID: pipelineID, fromIndex: fromIndex, toIndex: toIndex,
                fromText: fromText, toText: toText)
        case .fallback(let reason, let input):
            self = .fallback(reason: reason, input: input)
        case .dropped(let count):
            self = .dropped(count: count)
        case .policy(let lever, let value, let action, let note):
            self = .policy(lever: lever, value: value, action: action, note: note)
        // Remote viewers get summary-only kernel rows until the platform plan's C3 trace model
        // replaces this feed (a wire tag for the structured gate facts isn't worth adding first).
        case .kernel:
            self = .unknown
        }
    }
}

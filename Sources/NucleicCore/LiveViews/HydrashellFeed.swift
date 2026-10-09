import Foundation
import Observation
import NucleicLiveViews
import HydrangeaProtocol

/// What the Hydrashell Viewer reads its rows from. ``HydrashellEventLog`` for a chat this Mac
/// owns; ``RemoteHydrashellFeed`` for a peer-owned chat, fed by the owner's
/// `com.nucleic.view.shell` live view (docs/REMOTE_LIVE_VIEWS.md §6.1, §10). The panel is the same
/// either way.
@MainActor
public protocol HydrashellFeed: AnyObject {
    func events(for sessionID: SessionID) -> [HydrashellEvent]
    func environments(for sessionID: SessionID) -> [HydrashellEnvironment]
    func total(for sessionID: SessionID) -> Int
    func total(for sessionID: SessionID, kind: HydrashellEvent.Kind) -> Int
    func stages(
        for sessionID: SessionID, pipeline: HydrashellPipelineKey
    ) -> [Int: HydrashellPipelineStage]
    func clear(sessionID: SessionID)
    /// Make `event`'s whole preview available, for a row that is being expanded. A remote row
    /// carries only the preview's head; the rest is fetched on demand.
    func loadPayload(of event: HydrashellEvent)
}

extension HydrashellEventLog: HydrashellFeed {
    /// Every local row already holds its whole preview.
    public func loadPayload(of event: HydrashellEvent) {}
}

/// A peer-owned chat's hydrashell rows, mirrored from the owner's shell live view.
///
/// One per (host, session), shared by every panel showing it: the Hydrashell Viewer and the VM
/// Monitor's pinned copy filter the same rows locally rather than opening two views. The view is
/// open only while some panel is ``attach()``ed, and lingers briefly after the last one leaves so
/// switching tabs doesn't cost a fresh snapshot.
///
/// Frames are decoded off the main actor; only the fold into rows runs here.
@MainActor
@Observable
public final class RemoteHydrashellFeed: HydrashellFeed {
    public enum Status: Equatable, Sendable {
        case connecting
        case live
        /// The connection dropped; retrying with backoff while a panel is attached.
        case reconnecting
        /// The owner can't serve this view — too old, or the session isn't there. Retried on the
        /// next attach.
        case unavailable(String)
    }

    /// Opens a view on the owning peer. Throws ``Unavailable`` when the peer can't serve it at
    /// all (not a transient failure).
    public typealias Opener = @Sendable (
        _ namespace: String, _ params: JSONValue, _ resume: LiveViewResume?
    ) async throws -> LiveView

    public struct Unavailable: Error, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    public let hostID: String
    public let sessionID: SessionID
    public private(set) var status: Status = .connecting

    /// Oldest first, capped at the requested tail.
    private var rows: [HydrashellEvent] = []
    private var environmentTable: [HydrashellEnvironment] = []
    private var totals: [String: Int] = [:]
    private var pipelines: [HydrashellPipelineKey: [Int: HydrashellPipelineStage]] = [:]
    /// Rows hidden by Clear. The owner's log is the owner's to clear, so a viewer only hides what
    /// it has already seen.
    private var clearedThrough: UInt64?

    @ObservationIgnored private var shells: [String] = []
    @ObservationIgnored private var indexBySeq: [UInt64: Int] = [:]
    @ObservationIgnored private var pipelineOrder: [HydrashellPipelineKey] = []
    /// Rows whose `preview` is only the head the view carried.
    @ObservationIgnored private var partialPreviews: Set<UInt64> = []
    @ObservationIgnored private var loadingPayloads: Set<UInt64> = []
    @ObservationIgnored private var epoch: String?
    @ObservationIgnored private var resume: LiveViewResume?

    @ObservationIgnored private let opener: Opener
    @ObservationIgnored private let optimize: @Sendable () -> Bool
    @ObservationIgnored private let onIdle: @MainActor (RemoteHydrashellFeed) -> Void
    @ObservationIgnored private var attachments = 0
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var linger: Task<Void, Never>?

    static let tail = ShellViewParams.macTail
    static let pipelineCapacity = 256
    static let lingerDuration: Duration = .seconds(20)

    public init(
        hostID: String, sessionID: SessionID,
        optimize: @escaping @Sendable () -> Bool = { RemoteStreamingSettings.optimize() },
        opener: @escaping Opener,
        onIdle: @escaping @MainActor (RemoteHydrashellFeed) -> Void = { _ in }
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.optimize = optimize
        self.opener = opener
        self.onIdle = onIdle
    }

    // MARK: - Attachment

    /// Keep the view open for as long as the calling task runs — a panel's `.task`.
    public func attach() async {
        retain()
        defer { release() }
        // Nothing is ever yielded: iteration ends when the task is cancelled, which is the detach.
        let (idle, continuation) = AsyncStream<Void>.makeStream()
        for await _ in idle {}
        continuation.finish()
    }

    func retain() {
        attachments += 1
        linger?.cancel()
        linger = nil
        if pump == nil { startPump() }
    }

    func release() {
        attachments = max(0, attachments - 1)
        guard attachments == 0, linger == nil else { return }
        linger = Task { [weak self] in
            try? await Task.sleep(for: Self.lingerDuration)
            guard !Task.isCancelled, let self, self.attachments == 0 else { return }
            self.stop()
            self.onIdle(self)
        }
    }

    func stop() {
        pump?.cancel()
        pump = nil
        linger?.cancel()
        linger = nil
    }

    private func startPump() {
        if case .unavailable = status { status = .connecting }
        let opener = opener
        let params = ShellViewParams(
            tail: Self.tail, deflate: optimize() && LiveViewBlobCodec.canDeflate
        ).json
        pump = Task.detached(priority: .utility) { [weak self] in
            var backoff: Duration = .seconds(1)
            while !Task.isCancelled {
                let resume = await self?.resume
                let view: LiveView
                do {
                    view = try await opener(NucleicLiveViewNamespace.shell, params, resume)
                } catch let error as Unavailable {
                    await self?.setStatus(.unavailable(error.message))
                    return
                } catch {
                    guard await self?.retrying(after: error) == true else { return }
                    try? await Task.sleep(for: backoff)
                    backoff = min(backoff * 2, .seconds(30))
                    continue
                }
                do {
                    try await withTaskCancellationHandler {
                        for try await frame in view.frames {
                            let decoded = ShellViewFrame(frame)
                            guard let self else { return }
                            await self.apply(decoded, epoch: frame.epoch)
                            await self.noteResume(view.resumePoint)
                            backoff = .seconds(1)
                        }
                    } onCancel: {
                        Task { await view.close() }
                    }
                    // Finished normally: we closed it, or the owner completed the view.
                    return
                } catch {
                    guard await self?.retrying(after: error) == true else { return }
                    try? await Task.sleep(for: backoff)
                    backoff = min(backoff * 2, .seconds(30))
                }
            }
        }
    }

    private func setStatus(_ status: Status) { self.status = status }

    private func noteResume(_ point: LiveViewResume?) { resume = point }

    /// Whether `error` is worth another open, recording what the panel should say meanwhile.
    private func retrying(after error: any Error) -> Bool {
        if let terminated = error as? LiveViewTerminated, let reason = terminated.reason {
            switch reason {
            case .ownerGone, .budget, .tooManyViews, .error, .replaced:
                break
            case .unsupported:
                status = .unavailable("The host's Nucleic doesn't serve this panel. Update it to watch remotely.")
                return false
            case .forbidden:
                status = .unavailable("This device's access level can't view this panel.")
                return false
            case .notFound:
                status = .unavailable("The host no longer has this chat.")
                return false
            case .complete:
                return false
            }
        }
        status = .reconnecting
        return true
    }

    // MARK: - Folding frames

    func apply(_ decoded: ShellViewFrame, epoch: String) {
        switch decoded {
        case .snapshot(let snapshot):
            // A new epoch renumbers every row, so what was cleared no longer lines up.
            if self.epoch != epoch { clearedThrough = nil }
            self.epoch = epoch
            environmentTable = snapshot.environments.map(Self.environment)
            shells = snapshot.shells
            totals = snapshot.totals
            pipelines = [:]
            pipelineOrder = []
            partialPreviews = []
            loadingPayloads = []
            for stage in snapshot.stages {
                indexStage(
                    HydrashellPipelineStage(
                        command: stage.command, exitCode: stage.exitCode, length: stage.length),
                    at: stage.index,
                    key: HydrashellPipelineKey(shellID: shell(stage.shell), pipelineID: stage.pipelineID))
            }
            var fresh: [HydrashellEvent] = []
            fresh.reserveCapacity(snapshot.rows.count)
            for row in snapshot.rows {
                guard let event = event(for: row) else { continue }
                fresh.append(event)
            }
            rows = fresh
            reindex()
        case .delta(let delta):
            guard self.epoch == epoch else { return }
            environmentTable += delta.newEnvironments.map(Self.environment)
            shells += delta.newShells
            if let newTotals = delta.totals { totals = newTotals }
            var appended = false
            for row in delta.upserts {
                guard let event = event(for: row) else { continue }
                if let index = indexBySeq[row.seq] {
                    rows[index] = event
                } else {
                    rows.append(event)
                    indexBySeq[row.seq] = rows.count - 1
                    appended = true
                }
            }
            if appended, rows.count > Self.tail {
                let dropped = rows.count - Self.tail
                for event in rows.prefix(dropped) { partialPreviews.remove(event.seq) }
                rows.removeFirst(dropped)
                reindex()
            }
        case .ignored:
            return
        }
        if status != .live { status = .live }
    }

    private func reindex() {
        indexBySeq = Dictionary(
            uniqueKeysWithValues: rows.enumerated().map { ($0.element.seq, $0.offset) })
    }

    private func shell(_ index: Int) -> String {
        shells.indices.contains(index) ? shells[index] : ""
    }

    private func event(for row: ShellViewRow) -> HydrashellEvent? {
        // A kind this build doesn't know has no filter slot or badge to show it under.
        guard let kind = HydrashellEvent.Kind(rawValue: row.kind) else { return nil }
        let environment = environmentTable.indices.contains(row.environment)
            ? environmentTable[row.environment] : .agent
        let event = HydrashellEvent(
            seq: row.seq, at: Date(timeIntervalSince1970: Double(row.atMs) / 1000),
            sessionID: sessionID, environment: environment, shellID: shell(row.shell),
            kind: kind, summary: row.summary, detail: row.detail,
            details: kind == .kernel ? Self.kernelDetails(summary: row.summary) : Self.details(row.details),
            preview: row.previewHead, bytes: row.bytes,
            truncated: row.truncated, hash: row.hash, isRunning: row.isRunning)
        if row.previewMore { partialPreviews.insert(row.seq) } else { partialPreviews.remove(row.seq) }
        if case .command(let argv, _, let exitCode, _, .some(let slot)) = event.details,
            let key = event.pipelineKey
        {
            indexStage(
                HydrashellPipelineStage(
                    command: argv.joined(separator: " "), exitCode: exitCode, length: slot.length),
                at: slot.index, key: key)
        }
        return event
    }

    private func indexStage(_ stage: HydrashellPipelineStage, at index: Int, key: HydrashellPipelineKey) {
        if pipelines[key] == nil {
            pipelineOrder.append(key)
            if pipelineOrder.count > Self.pipelineCapacity {
                pipelines[pipelineOrder.removeFirst()] = nil
            }
        }
        pipelines[key, default: [:]][index] = stage
    }

    nonisolated static func environment(_ wire: ShellViewEnvironment) -> HydrashellEnvironment {
        HydrashellEnvironment(
            kind: HydrashellEnvironment.Kind(rawValue: wire.kind) ?? .host, id: wire.id,
            label: wire.label)
    }

    /// The wire carries no structured gate facts (`ShellViewDetails` has no kernel tag), but the
    /// owner's summary leads with a refusal's verdict, so a remote kernel row can still be styled
    /// as one. The empty `gate` and `target` tell the row to read its summary instead.
    nonisolated static func kernelDetails(summary: String) -> HydrashellEvent.Details {
        let verdict: HydrashellKernelVerdict =
            summary.hasPrefix("denied ") ? .denied : summary.hasPrefix("would deny ") ? .wouldDeny : .observed
        return .kernel(
            gate: "", target: "", verdict: verdict.rawValue, command: "", pid: 0, operation: nil,
            port: nil, guestSeq: 0)
    }

    nonisolated static func details(_ wire: ShellViewDetails) -> HydrashellEvent.Details {
        switch wire {
        case .command(let argv, let cwd, let exitCode, let durationMs, let pipeline):
            .command(
                argv: argv, cwd: cwd, exitCode: exitCode, durationMs: durationMs,
                pipeline: pipeline.map {
                    HydrashellPipelineSlot(id: $0.id, index: $0.index, length: $0.length)
                })
        case .directory(let from, let to): .directory(from: from, to: to)
        case .environment(let op, let names): .environment(op: op, names: names)
        case .redirect(let op, let fd, let target): .redirect(op: op, fd: fd, target: target)
        case .substitution: .substitution
        case .pipe(let pipelineID, let fromIndex, let toIndex, let fromText, let toText):
            .pipe(
                pipelineID: pipelineID, fromIndex: fromIndex, toIndex: toIndex,
                fromText: fromText, toText: toText)
        case .fallback(let reason, let input): .fallback(reason: reason, input: input)
        case .dropped(let count): .dropped(count: count)
        case .policy(let lever, let value, let action, let note):
            .policy(lever: lever, value: value, action: action, note: note)
        // A newer owner's structure this build can't lay out. The fieldless case renders the
        // row from its summary, which the owner always fills in.
        case .unknown: .substitution
        }
    }

    // MARK: - HydrashellFeed

    public func events(for sessionID: SessionID) -> [HydrashellEvent] {
        guard sessionID == self.sessionID else { return [] }
        guard let clearedThrough else { return rows }
        return rows.filter { $0.seq > clearedThrough }
    }

    public func environments(for sessionID: SessionID) -> [HydrashellEnvironment] {
        Array(Set(events(for: sessionID).map(\.environment)))
    }

    public func total(for sessionID: SessionID) -> Int {
        sessionID == self.sessionID ? totals.values.reduce(0, +) : 0
    }

    public func total(for sessionID: SessionID, kind: HydrashellEvent.Kind) -> Int {
        sessionID == self.sessionID ? totals[kind.rawValue] ?? 0 : 0
    }

    public func stages(
        for sessionID: SessionID, pipeline: HydrashellPipelineKey
    ) -> [Int: HydrashellPipelineStage] {
        sessionID == self.sessionID ? pipelines[pipeline] ?? [:] : [:]
    }

    public func clear(sessionID: SessionID) {
        guard sessionID == self.sessionID, let newest = rows.last?.seq else { return }
        clearedThrough = newest
    }

    /// Fetch the rest of a row's preview through a one-shot `shell-payload` view.
    public func loadPayload(of event: HydrashellEvent) {
        let seq = event.seq
        guard partialPreviews.contains(seq), !loadingPayloads.contains(seq), let epoch else { return }
        loadingPayloads.insert(seq)
        let params = ShellPayloadParams(
            seq: seq, epoch: epoch, deflate: optimize() && LiveViewBlobCodec.canDeflate
        ).json
        let opener = opener
        Task.detached(priority: .userInitiated) { [weak self] in
            var preview: String?
            if let view = try? await opener(NucleicLiveViewNamespace.shellPayload, params, nil) {
                do {
                    for try await frame in view.frames {
                        let unpacked = try LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob)
                        if unpacked.kind == ShellPayloadParams.kind {
                            preview = String(decoding: unpacked.blob, as: UTF8.self)
                        }
                        break
                    }
                } catch {}
                await view.close()
            }
            await self?.finishPayload(seq: seq, epoch: epoch, preview: preview)
        }
    }

    private func finishPayload(seq: UInt64, epoch: String, preview: String?) {
        loadingPayloads.remove(seq)
        guard let preview, epoch == self.epoch, let index = indexBySeq[seq] else { return }
        let old = rows[index]
        rows[index] = HydrashellEvent(
            seq: old.seq, at: old.at, sessionID: old.sessionID, environment: old.environment,
            shellID: old.shellID, kind: old.kind, summary: old.summary, detail: old.detail,
            details: old.details, preview: preview, bytes: old.bytes, truncated: old.truncated,
            hash: old.hash, isRunning: old.isRunning)
        partialPreviews.remove(seq)
    }
}

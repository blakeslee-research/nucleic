import HydrangeaNode
#if canImport(SwiftTerm) && os(macOS)
import Foundation
import NucleicLiveViews
import HydrangeaProtocol

/// Streams one of a chat's shared shells as `com.nucleic.view.terminal` (docs/REMOTE_LIVE_VIEWS.md
/// §7) and types what the viewer sends into it. The viewer is a client of the ``SharedTerminal``
/// exactly as the Mac's own Terminal panel is.
///
/// Output is never sent a PTY read at a time. It collects in a window sized to the path and to
/// whether the viewer is typing: short while keys are arriving, so echo feels immediate; longer
/// otherwise, so a `swift build` scrolling past costs a few frames a second rather than hundreds.
/// A viewer that falls far behind — congestion, a pause — gets the ring replayed instead of the
/// backlog, which the terminal already bounds.
@MainActor
final class TerminalViewProducer: HydrangeaLiveViewProducer {
    /// Input on this view within this long counts as typing.
    static let typingWindow = Duration.milliseconds(250)
    /// Past this much unsent output, replaying the ring is cheaper than sending the backlog.
    static let maxPending = 64 * 1024

    private let host: TerminalHost
    private let sessionID: SessionID
    private let workingDirectory: String
    private let sink: HydrangeaLiveViewSink
    private let canWrite: Bool
    private var params: TerminalViewParams
    private var path: LiveViewPath
    private var paused: Bool

    private var terminal: SharedTerminal?
    private var client: UUID?
    private var observer: UUID?
    /// Names one attachment: a switch to another terminal starts a new one.
    private var epoch = ""
    private var pending: [UInt8] = []
    /// The viewer's screen can't be patched: first attach, a switch, a resync, or a lost backlog.
    private var needsScreen = true
    private var stateDirty = false
    private var lastInput: ContinuousClock.Instant?
    private var flushTask: Task<Void, Never>?
    private var cancelled = false

    init(
        host: TerminalHost, sessionID: SessionID, workingDirectory: String,
        params: TerminalViewParams, canWrite: Bool, sink: HydrangeaLiveViewSink,
        path: LiveViewPath, paused: Bool
    ) {
        self.host = host
        self.sessionID = sessionID
        self.workingDirectory = workingDirectory
        self.params = params
        self.canWrite = canWrite
        self.sink = sink
        self.path = path
        self.paused = paused
    }

    /// Attach (starting a shell if asked or if the chat has none) and send the first screen.
    func start() throws {
        try attach()
        observer = host.observe(sessionID) { [weak self] in self?.stateChanged() }
        schedule(immediately: true)
    }

    // MARK: HydrangeaLiveViewProducer

    func update(params json: JSONValue) async {
        guard let next = TerminalViewParams(json: json), !cancelled else { return }
        let switching = next.new == true
            || (next.terminalID != nil && next.terminalID != terminal?.id)
        let resized = next.cols != params.cols || next.rows != params.rows
        params = next
        if switching {
            do { try attach() } catch {
                // At the cap: stay on the current terminal; the viewer sees no switch.
                params.terminalID = terminal?.id
                params.new = nil
            }
            schedule(immediately: true)
        } else if resized, let terminal, let client {
            terminal.resize(client, cols: next.cols, rows: next.rows)
        }
    }

    func setPaused(_ paused: Bool) async {
        guard paused != self.paused else { return }
        self.paused = paused
        if paused {
            // Nothing collects while paused; the screen is rebuilt on return.
            flushTask?.cancel()
            flushTask = nil
            pending.removeAll()
            needsScreen = true
        } else {
            schedule(immediately: true)
        }
    }

    func resync() async {
        needsScreen = true
        schedule(immediately: true)
    }

    func pathChanged(_ path: LiveViewPath) async { self.path = path }

    func handleInput(_ input: LiveViewInput) async throws {
        guard canWrite else { throw LiveViewTerminated(reason: .forbidden) }
        guard let parsed = TerminalInput(body: input.body, blob: input.blob) else {
            throw LiveViewPayloadError.malformed("not a terminal input")
        }
        guard let terminal, let client else { return }
        switch parsed {
        case .keys(let bytes):
            lastInput = .now
            terminal.write(bytes, from: client)
        case .reply(let bytes):
            terminal.reply(bytes, from: client)
        case .resize(let cols, let rows):
            params.cols = cols
            params.rows = rows
            terminal.resize(client, cols: cols, rows: rows)
        case .terminate:
            terminal.terminate()
        }
    }

    func cancel() async {
        cancelled = true
        flushTask?.cancel()
        flushTask = nil
        detachClient()
        if let observer { host.removeObserver(observer, for: sessionID) }
        observer = nil
    }

    // MARK: Attaching

    private func attach() throws {
        let next = try host.attach(
            sessionID: sessionID, workingDirectory: workingDirectory,
            terminalID: params.terminalID, new: params.new == true)
        detachClient()
        terminal = next
        // Pin the attachment, so a later params update without a switch doesn't start another.
        params.terminalID = next.id
        params.new = nil
        epoch = next.id + "-" + String(UUID().uuidString.prefix(6)).lowercased()
        client = next.connect(cols: params.cols, rows: params.rows) { [weak self] bytes in
            self?.output(bytes)
        }
        pending.removeAll()
        needsScreen = true
        stateDirty = false
    }

    private func detachClient() {
        if let client, let terminal { terminal.disconnect(client) }
        client = nil
    }

    // MARK: Collecting

    private func output(_ bytes: ArraySlice<UInt8>) {
        guard !cancelled, !paused, !needsScreen else { return }
        pending.append(contentsOf: bytes)
        if pending.count > Self.maxPending {
            pending.removeAll()
            needsScreen = true
        }
        schedule()
    }

    private func stateChanged() {
        guard !cancelled else { return }
        stateDirty = true
        schedule()
    }

    /// The coalescing window for this path, shorter while the viewer is typing.
    private var window: Duration {
        let relayed = path.pathClass == .relayed
        let typing = lastInput.map { ContinuousClock.now - $0 < Self.typingWindow } ?? false
        switch (relayed, typing) {
        case (false, false): return .milliseconds(33)
        case (false, true): return .milliseconds(16)
        case (true, false): return .milliseconds(250)
        case (true, true): return .milliseconds(50)
        }
    }

    private func schedule(immediately: Bool = false) {
        guard !cancelled, !paused, flushTask == nil else { return }
        let delay = immediately ? Duration.zero : window
        flushTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            await self?.flush()
        }
    }

    private func flush() async {
        while !Task.isCancelled, !cancelled, !paused, sink.isOpen, sink.isCongested {
            // Output keeps collecting meanwhile, and turns into a screen if it outgrows the cap.
            await sink.waitForCredit()
        }
        guard !Task.isCancelled, !cancelled, !paused, sink.isOpen, let terminal else {
            flushTask = nil
            return
        }
        if needsScreen {
            needsScreen = false
            stateDirty = false
            pending.removeAll()
            let replay = terminal.replay()
            let state = state(of: terminal)
            let (deflate, epoch) = (params.deflate, self.epoch)
            let packed = await Task.detached(priority: .userInitiated) {
                LiveViewBlobCodec.pack(bytes: replay, kind: TerminalViewParams.screenKind, deflate: deflate)
            }.value
            if !cancelled, epoch == self.epoch {
                sink.emit(
                    epoch: epoch, mode: .replace,
                    body: TerminalViewFrame.screenBody(packed: packed.body, state: state),
                    blob: packed.blob)
            }
        } else {
            if !pending.isEmpty {
                let bytes = Data(pending)
                pending.removeAll(keepingCapacity: true)
                let packed = LiveViewBlobCodec.pack(
                    bytes: bytes, kind: TerminalViewParams.outputKind, deflate: params.deflate)
                // Refused while the node waits for a `replace` (it lost a frame): send one.
                if sink.emit(epoch: epoch, mode: .append, body: packed.body, blob: packed.blob) == nil,
                    sink.isOpen
                {
                    needsScreen = true
                }
            }
            if stateDirty {
                stateDirty = false
                sink.emit(epoch: epoch, mode: .event, body: state(of: terminal).json)
            }
        }
        flushTask = nil
        if needsScreen || stateDirty || !pending.isEmpty { schedule() }
    }

    private func state(of terminal: SharedTerminal) -> TerminalState {
        TerminalState(
            terminals: host.summaries(for: sessionID), terminalID: terminal.id,
            cols: terminal.cols, rows: terminal.rows, exitCode: terminal.exitCode,
            writable: canWrite)
    }
}
#endif

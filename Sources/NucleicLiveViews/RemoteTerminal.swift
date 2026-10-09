import Foundation
import HydrangeaProtocol
import Observation

/// The viewer side of `com.nucleic.view.terminal` (docs/REMOTE_LIVE_VIEWS.md §7), shared by a peer
/// Mac's Terminal panel and the phone's terminal sheet: one of the chat's shells on its owner,
/// attached, with keystrokes riding the same view.
///
/// The emulator belongs to the UI. This hands it bytes — ``onScreen`` to reset and rebuild,
/// ``onOutput`` to append — and keeps its own copy of the recent output, so a UI that comes and
/// goes (a sheet reopened, a panel re-rendered) rebuilds from ``replay()`` without asking the host.
@MainActor
@Observable
public final class RemoteTerminal {
    public enum Phase: Equatable, Sendable {
        case connecting
        case live
        case reconnecting
        case unavailable(String)
    }

    public let hostID: String
    public let sessionID: SessionID
    public private(set) var phase: Phase = .connecting
    /// The attached shell and its siblings, as the host last described them.
    public private(set) var state: TerminalState?

    public var title: String? { state?.attached?.title }
    public var isRunning: Bool { state?.attached?.isRunning ?? false }
    public var canType: Bool { state?.writable == true && phase == .live && isRunning }

    /// Reset the emulator and feed these bytes (they begin with RIS).
    @ObservationIgnored public var onScreen: (@MainActor (Data) -> Void)?
    /// Feed these bytes.
    @ObservationIgnored public var onOutput: (@MainActor (Data) -> Void)?

    @ObservationIgnored private var params: TerminalViewParams
    @ObservationIgnored private let opener: RemoteFilesOpener
    @ObservationIgnored private var running = false
    @ObservationIgnored private var view: LiveView?
    @ObservationIgnored private var mirror = TerminalOutputRing(capacity: 256 * 1024)
    @ObservationIgnored private var outbox: [TerminalInput] = []
    @ObservationIgnored private var draining = false

    public init(
        hostID: String, sessionID: SessionID, cols: Int = 80, rows: Int = 24,
        deflate: Bool = RemoteStreamingSettings.optimize(), opener: @escaping RemoteFilesOpener
    ) {
        self.hostID = hostID
        self.sessionID = sessionID
        self.params = TerminalViewParams(
            cols: cols, rows: rows, deflate: deflate && LiveViewBlobCodec.canDeflate)
        self.opener = opener
    }

    /// Keep the terminal attached for as long as the calling task runs. One runner at a time; a
    /// second call returns at once.
    public func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled {
            let view: LiveView
            do {
                view = try await opener(NucleicLiveViewNamespace.terminal, params.json, nil)
            } catch {
                guard retrying(after: error) else { return }
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(30))
                continue
            }
            self.view = view
            backoff = .seconds(1)
            do {
                try await withTaskCancellationHandler {
                    for try await frame in view.frames { apply(TerminalViewFrame(frame)) }
                } onCancel: {
                    Task { await view.close() }
                }
                self.view = nil
                // The host ended the view: the chat went away or sharing was switched off.
                if !Task.isCancelled { phase = .unavailable("The host closed this terminal.") }
                return
            } catch {
                self.view = nil
                guard retrying(after: error) else { return }
                try? await Task.sleep(for: backoff)
                backoff = min(backoff * 2, .seconds(30))
            }
        }
        view = nil
    }

    /// Everything the host has sent recently, starting with RIS: what a fresh emulator replays.
    public func replay() -> Data { mirror.replay() }

    // MARK: Input

    /// Bytes the emulator produced from a keystroke or a paste.
    public func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        enqueue(.keys(bytes))
    }

    /// Bytes the emulator produced answering a query in the output; the host keeps them only
    /// while this viewer is the active one. Never send an answer to a replayed screen: that query
    /// was answered long ago.
    public func reply(_ bytes: Data) {
        guard !bytes.isEmpty, canType else { return }
        enqueue(.reply(bytes))
    }

    /// The UI's emulator is now this size.
    public func resize(cols: Int, rows: Int) {
        let cols = TerminalViewParams.clampCols(cols)
        let rows = TerminalViewParams.clampRows(rows)
        guard cols != params.cols || rows != params.rows else { return }
        params.cols = cols
        params.rows = rows
        enqueue(.resize(cols: cols, rows: rows))
    }

    /// Hang up the attached shell.
    public func terminate() { enqueue(.terminate) }

    /// Attach to another of the chat's shells.
    public func switchTo(_ terminalID: String) {
        guard terminalID != params.terminalID else { return }
        params.terminalID = terminalID
        params.new = nil
        pushParams()
    }

    /// Start another shell and attach to it.
    public func newTerminal() {
        params.new = true
        pushParams()
    }

    private func pushParams() {
        guard let view else { return }
        let json = params.json
        Task { await view.update(params: json) }
    }

    /// Inputs go one at a time, in order; runs of keys merge into one input and a run of resizes
    /// sends only the last.
    private func enqueue(_ input: TerminalInput) {
        switch (outbox.last, input) {
        case (.keys(let queued)?, .keys(let more)) where queued.count + more.count <= LiveViewLimits.maxInputBlobBytes:
            outbox[outbox.count - 1] = .keys(queued + more)
        case (.resize?, .resize):
            outbox[outbox.count - 1] = input
        default:
            outbox.append(input)
        }
        guard !draining else { return }
        draining = true
        Task { await drain() }
    }

    private func drain() async {
        defer { draining = false }
        while !outbox.isEmpty {
            guard let view else {
                // Keys typed into a disconnected terminal would land out of context later.
                outbox.removeAll()
                return
            }
            let next = outbox.removeFirst()
            let encoded = next.encoded
            _ = try? await view.send(encoded.body, blob: encoded.blob)
        }
    }

    // MARK: Frames

    private func apply(_ frame: TerminalViewFrame) {
        switch frame {
        case .screen(let state, let bytes):
            adopt(state)
            mirror = TerminalOutputRing(capacity: mirror.capacity)
            mirror.append(bytes.dropFirst(TerminalOutputRing.reset.count))
            if phase != .live { phase = .live }
            onScreen?(bytes)
        case .output(let bytes):
            mirror.append(bytes)
            onOutput?(bytes)
        case .state(let state):
            adopt(state)
        case .inputRejected, .unknown:
            break
        }
    }

    private func adopt(_ state: TerminalState) {
        if self.state != state { self.state = state }
        // Pin the attachment, so a reconnect lands on the same shell.
        params.terminalID = state.terminalID
        params.new = nil
    }

    private func retrying(after error: any Error) -> Bool {
        if let terminated = error as? LiveViewTerminated, let reason = terminated.reason {
            switch reason {
            case .ownerGone, .budget, .tooManyViews, .error, .replaced:
                break
            case .unsupported, .forbidden, .notFound:
                phase = .unavailable(Self.describe(error))
                return false
            case .complete:
                return false
            }
        }
        phase = .reconnecting
        return true
    }

    /// A viewer's words for an open that failed.
    public static func describe(_ error: any Error) -> String {
        guard let terminated = error as? LiveViewTerminated, let reason = terminated.reason else {
            return "The host is unreachable."
        }
        switch reason {
        case .unsupported:
            return "The host's Nucleic doesn't serve terminals. Update it to use its shells remotely."
        case .forbidden:
            return "The host doesn't share its terminals with this device. It takes control access, and the host's “Let paired devices use this Mac's terminals” setting."
        case .notFound:
            return "The host has no worktree for this chat yet."
        default:
            return "The host is unreachable."
        }
    }
}

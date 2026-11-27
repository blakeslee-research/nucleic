import AppKit
import NucleicCore
import NucleicLiveViews
import SwiftTerm
import SwiftUI

/// A full interactive terminal rooted at the session's worktree — a real pseudo-terminal, so
/// `vim`, `top`, `git rebase -i`, etc. all work.
///
/// The shell isn't the panel's. On this Mac's own chats it lives in ``TerminalHost``, so closing
/// and reopening the panel reattaches to the running shell, and a paired device typing into the
/// chat's terminal types into this very one. On a peer-owned chat the shell lives on the owner and
/// the panel attaches to it through `com.nucleic.view.terminal` (docs/REMOTE_LIVE_VIEWS.md §7).
/// Either way the panel is one emulator, and a chat may run several shells, picked from its bar.
struct TerminalPanel: View {
    let session: Session?
    @Environment(AppStore.self) private var store

    var body: some View {
        if let session, let dir = session.worktreePath {
            LocalTerminalPane(sessionID: session.id, workingDirectory: dir)
        } else if let session, store.remoteWorktreeFiles(for: session.id) != nil {
            RemoteTerminalPane(sessionID: session.id)
        } else {
            TerminalPlaceholder(
                symbol: "terminal", title: "No worktree yet",
                detail: "The terminal opens once this chat has provisioned its worktree.")
        }
    }
}

// MARK: - Panes

/// A shell on this Mac, held by the store's ``TerminalHost``.
private struct LocalTerminalPane: View {
    let sessionID: SessionID
    let workingDirectory: String
    @Environment(AppStore.self) private var store
    @Environment(TerminalCommandBus.self) private var commands
    @Environment(\.colorScheme) private var colorScheme
    @State private var model: LocalTerminalModel?
    /// Round 6i (H3-D174, T6h-1): the pane shows "Start Terminal" instead of starting a login shell by itself, for a chat
    /// whose worktree lies inside an agent-writable folder (`TerminalStartCaution`).
    @State private var askingToStart = false
    @State private var confirming = false

    var body: some View {
        Group {
            if askingToStart {
                VStack(spacing: 8) {
                    TerminalPlaceholder(
                        symbol: "terminal", title: TerminalStartCaution.startTitle,
                        detail: TerminalStartCaution.startDetail)
                    Button(TerminalStartCaution.startButton) { confirming = true }
                        .padding(.bottom, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: TerminalTheme.background(colorScheme)))
            } else if let model {
                TerminalPaneChrome(
                    link: model,
                    state: TerminalPaneState(
                        terminals: model.terminals, attachedID: model.attachedID,
                        isRunning: model.isRunning, exitCode: model.exitCode,
                        note: model.failure),
                    colorScheme: colorScheme)
            } else {
                Color(nsColor: TerminalTheme.background(colorScheme))
            }
        }
        .onAppear {
            if Self.mustAsk(store: store, sessionID: sessionID, workingDirectory: workingDirectory) {
                askingToStart = true
            } else {
                ensureModel().start()
            }
        }
        .onDisappear { model?.stop() }
        .task(id: commands.pending?.id) {
            // While the pane asks, no command is consumed and no shell starts: the command stays pending and runs after
            // the user agrees. (`mustAsk` as well, in case this task begins before `onAppear` has set `askingToStart`.)
            guard !askingToStart,
                  !Self.mustAsk(store: store, sessionID: sessionID, workingDirectory: workingDirectory)
            else { return }
            guard let pending = commands.pending else { return }
            await ensureModel().run(pending.command)
            commands.consume(pending.id)
        }
        // The warning of "Open in Terminal" (round 6h; the store's texts), shown on the click of "Start Terminal". Agreeing
        // is remembered for this chat until the app quits.
        // Round 6j (H3-D212, M95): this dialog has its own title, "Start a terminal in this chat's folder?".
        .confirmationDialog(
            TerminalStartCaution.startConfirmTitle,
            isPresented: $confirming,
            titleVisibility: .visible
        ) {
            Button(TerminalStartCaution.startButton) {
                TerminalStartCaution.agree(sessionID)
                askingToStart = false
                ensureModel().start()
                if let pending = commands.pending {
                    Task {
                        await ensureModel().run(pending.command)
                        commands.consume(pending.id)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(AppStore.hostGitOpenTerminalWarningText)
        }
    }

    /// Whether the pane must ask before it starts a shell: inside an agent-writable folder (or no answer), no shell of this
    /// chat running yet, and not agreed this run. `store.hostGitIgnoresRepositoryRoutes(root:)` is "inside". Round 6j
    /// (K2-3): "a shell runs" counts only a RUNNING shell: `TerminalHost` keeps exited shells until the next start prunes
    /// them, and an exited one would let the pane start a fresh login shell with no question.
    @MainActor
    private static func mustAsk(store: AppStore, sessionID: SessionID, workingDirectory: String) -> Bool {
        TerminalStartCaution.shouldAsk(
            insideAgentWritableRoot: store.hostGitIgnoresRepositoryRoutes(root: workingDirectory),
            hasRunningShell: store.terminalHost.terminals(for: sessionID).contains { $0.isRunning },
            agreed: TerminalStartCaution.isAgreed(sessionID))
    }

    @discardableResult
    private func ensureModel() -> LocalTerminalModel {
        if let model { return model }
        let made = LocalTerminalModel(
            host: store.terminalHost, sessionID: sessionID, workingDirectory: workingDirectory)
        model = made
        return made
    }
}

/// A shell on a peer-owned chat's host.
private struct RemoteTerminalPane: View {
    let sessionID: SessionID
    @Environment(AppStore.self) private var store
    @Environment(TerminalCommandBus.self) private var commands
    @Environment(\.colorScheme) private var colorScheme
    @State private var terminal: RemoteTerminal?

    var body: some View {
        Group {
            if let terminal {
                TerminalPaneChrome(
                    link: terminal,
                    state: TerminalPaneState(
                        terminals: terminal.state?.terminals ?? [],
                        attachedID: terminal.state?.terminalID,
                        isRunning: terminal.phase != .live || terminal.isRunning,
                        exitCode: terminal.state?.exitCode,
                        note: note(terminal), blocking: blocking(terminal)),
                    colorScheme: colorScheme)
            } else {
                Color(nsColor: TerminalTheme.background(colorScheme))
            }
        }
        .task {
            let terminal = self.terminal ?? store.remoteTerminal(for: sessionID)
            self.terminal = terminal
            await terminal?.run()
        }
        .task(id: commands.pending?.id) {
            guard let pending = commands.pending else { return }
            // Give the view a few seconds to attach before typing into it.
            for _ in 0..<50 where terminal?.canType != true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            terminal?.send(Data((pending.command + "\n").utf8))
            commands.consume(pending.id)
        }
    }

    private func hostName(_ terminal: RemoteTerminal) -> String {
        store.remoteHostName(terminal.hostID) ?? "the host"
    }

    private func note(_ terminal: RemoteTerminal) -> String? {
        switch terminal.phase {
        case .connecting: "Connecting to \(hostName(terminal))…"
        case .reconnecting: "Reconnecting to \(hostName(terminal))…"
        case .live: "On \(hostName(terminal))"
        case .unavailable: nil
        }
    }

    private func blocking(_ terminal: RemoteTerminal) -> String? {
        if case .unavailable(let message) = terminal.phase { return message }
        return nil
    }
}

// MARK: - Chrome

private struct TerminalPaneState {
    var terminals: [TerminalSummary]
    var attachedID: String?
    var isRunning: Bool
    var exitCode: Int32?
    /// A line in the bar: where the shell runs, or why a new one didn't start.
    var note: String?
    /// Replaces the emulator: why there is no terminal to show.
    var blocking: String?
}

/// The bar (the chat's shells, and a new one) over the emulator, and the exited-shell banner.
private struct TerminalPaneChrome: View {
    let link: any TerminalPanelLink
    let state: TerminalPaneState
    let colorScheme: ColorScheme

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let blocking = state.blocking {
                TerminalPlaceholder(
                    symbol: "terminal", title: "Terminal unavailable", detail: blocking)
            } else {
                TerminalEmulator(link: link, colorScheme: colorScheme)
                    .background(Color(nsColor: TerminalTheme.background(colorScheme)))
                    .overlay(alignment: .bottom) { exitedBanner }
            }
        }
    }

    private var title: String {
        state.terminals.first { $0.id == state.attachedID }?.title ?? "Terminal"
    }

    private var bar: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(state.terminals) { terminal in
                    Button {
                        link.switchTo(terminal.id)
                    } label: {
                        if terminal.id == state.attachedID {
                            Label(terminal.title, systemImage: "checkmark")
                        } else {
                            Text(terminal.isRunning ? terminal.title : "\(terminal.title) (exited)")
                        }
                    }
                }
                if !state.terminals.isEmpty { Divider() }
                Button("New Terminal", systemImage: "plus") { link.newTerminal() }
            } label: {
                Text(title).font(.caption.weight(.medium)).lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(state.blocking != nil)
            Spacer(minLength: 4)
            if let note = state.note {
                Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .truncationMode(.middle)
            }
            Button {
                link.newTerminal()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("New terminal")
            .disabled(state.blocking != nil)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
    }

    @ViewBuilder
    private var exitedBanner: some View {
        if !state.isRunning, state.attachedID != nil {
            HStack(spacing: 10) {
                Text(state.exitCode.flatMap { $0 >= 0 ? "Shell exited with status \($0)" : nil }
                    ?? "Shell ended")
                    .font(.callout)
                Button("Restart") { link.newTerminal() }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(12)
        }
    }
}

private struct TerminalPlaceholder: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary)
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(detail)
                .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Emulator

/// What a Terminal panel's emulator talks to: a shell on this Mac, or one on a peer-owned chat's
/// host.
@MainActor
protocol TerminalPanelLink: AnyObject {
    /// Start handing the emulator bytes: `screen` resets and rebuilds it (the bytes begin with
    /// RIS), `output` extends it. A link with a shell attached replays its screen at once.
    func bindEmulator(
        screen: @escaping @MainActor (Data) -> Void,
        output: @escaping @MainActor (ArraySlice<UInt8>) -> Void)
    func unbindEmulator()
    /// Keystrokes and pastes.
    func sendKeys(_ bytes: ArraySlice<UInt8>)
    /// The emulator answering a query in the output.
    func sendReply(_ bytes: ArraySlice<UInt8>)
    func resize(cols: Int, rows: Int)
    func switchTo(_ terminalID: String)
    func newTerminal()
}

extension RemoteTerminal: TerminalPanelLink {
    func bindEmulator(
        screen: @escaping @MainActor (Data) -> Void,
        output: @escaping @MainActor (ArraySlice<UInt8>) -> Void
    ) {
        onScreen = screen
        onOutput = { output(ArraySlice($0)) }
        if phase == .live { screen(replay()) }
    }

    func unbindEmulator() {
        onScreen = nil
        onOutput = nil
    }

    func sendKeys(_ bytes: ArraySlice<UInt8>) { send(Data(bytes)) }
    func sendReply(_ bytes: ArraySlice<UInt8>) { reply(Data(bytes)) }
}

/// SwiftTerm's emulator view, fed by a ``TerminalPanelLink`` instead of a process of its own.
private struct TerminalEmulator: NSViewRepresentable {
    let link: any TerminalPanelLink
    let colorScheme: ColorScheme

    func makeCoordinator() -> TerminalEmulatorCoordinator { TerminalEmulatorCoordinator() }

    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        applyColors(to: view)
        view.terminalDelegate = context.coordinator
        context.coordinator.bind(view, to: link)
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        // Re-theme on appearance changes; the shell carries on regardless.
        applyColors(to: view)
        if context.coordinator.link !== link { context.coordinator.bind(view, to: link) }
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: TerminalEmulatorCoordinator) {
        // Detach only: the shell outlives the panel.
        coordinator.unbind()
    }

    private func applyColors(to view: TerminalView) {
        view.nativeBackgroundColor = TerminalTheme.background(colorScheme)
        view.nativeForegroundColor = TerminalTheme.foreground(colorScheme)
        view.caretColor = TerminalTheme.foreground(colorScheme)
    }
}

/// Routes the emulator's bytes to the link. Whatever the emulator sends while it is being fed is
/// an answer to a query in that output, not typing: it goes as a reply, which the shell only
/// takes from its active client — and not at all for a replayed screen, whose queries were
/// answered long ago.
@MainActor
final class TerminalEmulatorCoordinator: NSObject, @preconcurrency TerminalViewDelegate {
    private(set) var link: (any TerminalPanelLink)?
    private weak var view: TerminalView?
    private var feeding = false
    private var replaying = false

    func bind(_ view: TerminalView, to link: any TerminalPanelLink) {
        self.link?.unbindEmulator()
        self.link = link
        self.view = view
        link.bindEmulator(
            screen: { [weak self] bytes in self?.feed(ArraySlice(bytes), replay: true) },
            output: { [weak self] bytes in self?.feed(bytes, replay: false) })
        let terminal = view.getTerminal()
        link.resize(cols: terminal.cols, rows: terminal.rows)
    }

    func unbind() {
        link?.unbindEmulator()
        link = nil
    }

    private func feed(_ bytes: ArraySlice<UInt8>, replay: Bool) {
        guard let view else { return }
        feeding = true
        replaying = replay
        view.feed(byteArray: bytes)
        feeding = false
        replaying = false
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !feeding {
            link?.sendKeys(data)
        } else if !replaying {
            link?.sendReply(data)
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        link?.resize(cols: newCols, rows: newRows)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

// MARK: - Local model

/// The panel's attachment to one of a chat's shells in ``TerminalHost``, mirroring the host's
/// state for SwiftUI (the host's own objects aren't observable).
@MainActor
@Observable
final class LocalTerminalModel: TerminalPanelLink {
    let sessionID: SessionID
    let workingDirectory: String
    private(set) var terminals: [TerminalSummary] = []
    private(set) var attachedID: String?
    private(set) var exitCode: Int32?
    /// Why the last new shell didn't start.
    private(set) var failure: String?

    var isRunning: Bool { terminals.first { $0.id == attachedID }?.isRunning ?? false }

    @ObservationIgnored private let host: TerminalHost
    @ObservationIgnored private var terminal: SharedTerminal?
    @ObservationIgnored private var client: UUID?
    @ObservationIgnored private var observer: UUID?
    @ObservationIgnored private var cols = 80
    @ObservationIgnored private var rows = 24
    @ObservationIgnored private var launchedAt: ContinuousClock.Instant?
    @ObservationIgnored private var screen: (@MainActor (Data) -> Void)?
    @ObservationIgnored private var output: (@MainActor (ArraySlice<UInt8>) -> Void)?

    init(host: TerminalHost, sessionID: SessionID, workingDirectory: String) {
        self.host = host
        self.sessionID = sessionID
        self.workingDirectory = workingDirectory
    }

    /// Attach to the chat's most recent shell, starting one if it has none.
    func start() {
        guard observer == nil else { return }
        observer = host.observe(sessionID) { [weak self] in self?.refresh() }
        attach(terminalID: attachedID, new: false)
    }

    /// Let go of the shell, which keeps running.
    func stop() {
        detach()
        if let observer { host.removeObserver(observer, for: sessionID) }
        observer = nil
    }

    /// Type `command` and a return into the shell.
    func run(_ command: String) async {
        if terminal == nil { start() }
        // A shell started a moment ago needs its line editor up first, or the keys land ahead of
        // the prompt and are dropped.
        if let launchedAt {
            let settle = Duration.milliseconds(600) - (ContinuousClock.now - launchedAt)
            if settle > .zero { try? await Task.sleep(for: settle) }
        }
        guard let terminal, let client else { return }
        terminal.write(Array((command + "\n").utf8), from: client)
    }

    // MARK: TerminalPanelLink

    func bindEmulator(
        screen: @escaping @MainActor (Data) -> Void,
        output: @escaping @MainActor (ArraySlice<UInt8>) -> Void
    ) {
        self.screen = screen
        self.output = output
        if let terminal { screen(terminal.replay()) }
    }

    func unbindEmulator() {
        screen = nil
        output = nil
    }

    func sendKeys(_ bytes: ArraySlice<UInt8>) {
        guard let terminal, let client else { return }
        terminal.write(bytes, from: client)
    }

    func sendReply(_ bytes: ArraySlice<UInt8>) {
        guard let terminal, let client else { return }
        terminal.reply(bytes, from: client)
    }

    func resize(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
        guard let terminal, let client else { return }
        terminal.resize(client, cols: cols, rows: rows)
    }

    func switchTo(_ terminalID: String) {
        guard terminalID != attachedID else { return }
        attach(terminalID: terminalID, new: false)
    }

    func newTerminal() { attach(terminalID: nil, new: true) }

    // MARK: Attaching

    private func attach(terminalID: String?, new: Bool) {
        let known = Set(host.terminals(for: sessionID).map(\.id))
        let next: SharedTerminal
        do {
            next = try host.attach(
                sessionID: sessionID, workingDirectory: workingDirectory,
                terminalID: terminalID, new: new)
        } catch {
            failure = "This chat already runs \(TerminalHost.maxPerSession) shells."
            return
        }
        failure = nil
        guard next !== terminal else { return }
        detach()
        launchedAt = known.contains(next.id) ? nil : .now
        terminal = next
        client = next.connect(cols: cols, rows: rows) { [weak self] bytes in
            self?.output?(bytes)
        }
        screen?(next.replay())
        refresh()
    }

    private func detach() {
        let (terminal, client) = (self.terminal, self.client)
        self.terminal = nil
        self.client = nil
        if let terminal, let client { terminal.disconnect(client) }
    }

    private func refresh() {
        let list = host.summaries(for: sessionID)
        if list != terminals { terminals = list }
        if terminal?.id != attachedID { attachedID = terminal?.id }
        if terminal?.exitCode != exitCode { exitCode = terminal?.exitCode }
    }
}

enum TerminalTheme {
    static func background(_ scheme: ColorScheme) -> NSColor {
        scheme == .dark
            ? NSColor(srgbRed: 0.06, green: 0.065, blue: 0.08, alpha: 1)
            : NSColor(srgbRed: 0.99, green: 0.99, blue: 0.99, alpha: 1)
    }
    static func foreground(_ scheme: ColorScheme) -> NSColor {
        scheme == .dark
            ? NSColor(srgbRed: 0.86, green: 0.87, blue: 0.90, alpha: 1)
            : NSColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1)
    }
}

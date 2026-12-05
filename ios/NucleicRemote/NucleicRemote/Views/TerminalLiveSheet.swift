import SwiftUI
import SwiftTerm
import NucleicLiveViews
import HydrangeaProtocol

/// One of the chat's shells on its Mac — the phone's copy of the Mac's Terminal panel
/// (docs/REMOTE_LIVE_VIEWS.md §7). The very shell the Mac shows, typed into from here with the
/// system keyboard and SwiftTerm's key bar (esc, ctrl, tab, arrows).
///
/// The view is open only while the sheet is up *and* the app is active: backgrounding cancels
/// the task, which closes it, and coming back reattaches and rebuilds the screen. The shell
/// itself keeps running on the Mac either way.
struct TerminalLiveSheet: View {
    let hostName: String?
    @State private var terminal: RemoteTerminal
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    init(terminal: RemoteTerminal, hostName: String?) {
        self.hostName = hostName
        _terminal = State(initialValue: terminal)
    }

    var body: some View {
        NavigationStack {
            TerminalLiveEmulator(terminal: terminal, colorScheme: colorScheme)
                // SwiftTerm has a `Color` of its own.
                .background(SwiftUI.Color(TerminalLiveTheme.background(colorScheme)))
                .overlay { placeholder }
                .safeAreaInset(edge: .top, spacing: 0) { exitedBanner }
                .navigationTitle(terminal.title ?? "Terminal")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { terminalsMenu }
                    ToolbarItem(placement: .primaryPinned) { PanelDoneButton() }
                        .primaryActionPriority()
                }
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await terminal.run()
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        switch terminal.phase {
        case .connecting:
            ProgressView(hostName.map { "Connecting to \($0)…" } ?? "Connecting…")
        case .unavailable(let message):
            ContentUnavailableView(
                "Terminal unavailable", systemImage: "terminal", description: Text(message))
                .background(.background)
        case .live, .reconnecting:
            EmptyView()
        }
    }

    @ViewBuilder
    private var exitedBanner: some View {
        if terminal.phase == .reconnecting {
            banner("Reconnecting…", systemImage: "arrow.triangle.2.circlepath", action: nil)
        } else if terminal.phase == .live, terminal.state?.attached != nil, !terminal.isRunning {
            let status = terminal.state?.exitCode.flatMap { $0 >= 0 ? "Shell exited with status \($0)" : nil }
            banner(
                status ?? "Shell ended", systemImage: "stop.circle",
                action: ("Restart", { terminal.newTerminal() }))
        } else if terminal.phase == .live, terminal.state?.writable == false {
            banner("View only", systemImage: "eye", action: nil)
        }
    }

    private func banner(
        _ text: String, systemImage: String, action: (String, () -> Void)?
    ) -> some View {
        HStack(spacing: 8) {
            Label(text, systemImage: systemImage)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if let action {
                Button(action.0, action: action.1)
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    /// The chat's shells, as the Mac panel's switcher lists them, and a new one.
    private var terminalsMenu: some View {
        Menu {
            let attached = terminal.state?.terminalID
            ForEach(terminal.state?.terminals ?? [], id: \.id) { summary in
                Button {
                    terminal.switchTo(summary.id)
                } label: {
                    let title = summary.isRunning ? summary.title : "\(summary.title) (exited)"
                    if summary.id == attached {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
            Divider()
            Button {
                terminal.newTerminal()
            } label: {
                Label("New Terminal", systemImage: "plus")
            }
            .disabled(terminal.state?.writable != true)
        } label: {
            Label("Terminals", systemImage: "rectangle.stack")
        }
        .disabled(terminal.phase != .live)
    }
}

/// SwiftTerm's emulator, fed by the ``RemoteTerminal`` instead of a process of its own.
private struct TerminalLiveEmulator: UIViewRepresentable {
    let terminal: RemoteTerminal
    let colorScheme: ColorScheme

    func makeCoordinator() -> TerminalLiveCoordinator { TerminalLiveCoordinator() }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(
            frame: .zero, font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular))
        view.keyboardAppearance = colorScheme == .dark ? .dark : .light
        applyColors(to: view)
        view.terminalDelegate = context.coordinator
        context.coordinator.bind(view, to: terminal)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        applyColors(to: view)
        view.keyboardAppearance = colorScheme == .dark ? .dark : .light
        if context.coordinator.terminal !== terminal { context.coordinator.bind(view, to: terminal) }
    }

    static func dismantleUIView(_ view: TerminalView, coordinator: TerminalLiveCoordinator) {
        coordinator.unbind()
    }

    private func applyColors(to view: TerminalView) {
        view.nativeBackgroundColor = TerminalLiveTheme.background(colorScheme)
        view.nativeForegroundColor = TerminalLiveTheme.foreground(colorScheme)
        view.caretColor = TerminalLiveTheme.foreground(colorScheme)
    }
}

/// Routes the emulator's bytes to the terminal, as the Mac panel's coordinator does: whatever the
/// emulator sends while it is being fed answers a query in that output, so it goes as a reply
/// (which the Mac takes only from its active client), and not at all for a replayed screen.
@MainActor
private final class TerminalLiveCoordinator: NSObject, @preconcurrency TerminalViewDelegate {
    private(set) var terminal: RemoteTerminal?
    private weak var view: TerminalView?
    private var feeding = false
    private var replaying = false

    func bind(_ view: TerminalView, to terminal: RemoteTerminal) {
        unbind()
        self.terminal = terminal
        self.view = view
        terminal.onScreen = { [weak self] bytes in self?.feed(ArraySlice(bytes), replay: true) }
        terminal.onOutput = { [weak self] bytes in self?.feed(ArraySlice(bytes), replay: false) }
        if terminal.phase == .live { feed(ArraySlice(terminal.replay()), replay: true) }
        let size = view.getTerminal()
        terminal.resize(cols: size.cols, rows: size.rows)
    }

    func unbind() {
        terminal?.onScreen = nil
        terminal?.onOutput = nil
        terminal = nil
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
            terminal?.send(Data(data))
        } else if !replaying {
            terminal?.reply(Data(data))
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        terminal?.resize(cols: newCols, rows: newRows)
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        UIPasteboard.general.string = text
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) else {
            return
        }
        UIApplication.shared.open(url)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// The Mac Terminal panel's colors (`TerminalTheme`), so the shell looks the same on both.
private enum TerminalLiveTheme {
    static func background(_ scheme: ColorScheme) -> UIColor {
        scheme == .dark
            ? UIColor(red: 0.06, green: 0.065, blue: 0.08, alpha: 1)
            : UIColor(red: 0.99, green: 0.99, blue: 0.99, alpha: 1)
    }
    static func foreground(_ scheme: ColorScheme) -> UIColor {
        scheme == .dark
            ? UIColor(red: 0.86, green: 0.87, blue: 0.90, alpha: 1)
            : UIColor(red: 0.12, green: 0.13, blue: 0.15, alpha: 1)
    }
}

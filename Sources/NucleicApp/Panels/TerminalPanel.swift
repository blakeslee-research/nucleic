import SwiftUI
import AppKit
import SwiftTerm

/// A full interactive terminal rooted at the session's worktree. Wraps SwiftTerm's
/// `LocalProcessTerminalView`, which forks the user's login shell behind a real
/// pseudo-terminal — so `vim`, `top`, `git rebase -i`, etc. all work.
///
/// The shell is started once per (view identity); keying the panel on the session +
/// instance id (see `PanelHost`) gives each chat its own persistent shell that
/// survives SwiftUI re-renders but is torn down when the panel or session goes away.
struct TerminalPanel: View {
    let workingDirectory: String?
    @Environment(\.appPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let dir = workingDirectory {
            TerminalRepresentable(workingDirectory: dir, colorScheme: colorScheme)
                .background(Color(nsColor: TerminalTheme.background(colorScheme)))
        } else {
            VStack(spacing: 8) {
                Image(systemName: "terminal").font(.largeTitle).foregroundStyle(.tertiary)
                Text("No worktree yet")
                    .font(.callout).foregroundStyle(.secondary)
                Text("The terminal opens once this chat has provisioned its worktree.")
                    .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct TerminalRepresentable: NSViewRepresentable {
    let workingDirectory: String
    let colorScheme: ColorScheme

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: .zero)
        view.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        applyColors(to: view)

        // Launch an interactive login shell in the worktree. `currentDirectory` lands
        // us there; `-l` gives a login shell so the user's PATH/aliases are present.
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        view.startProcess(
            executable: shell, args: ["-l"], environment: nil, execName: nil,
            currentDirectory: workingDirectory)
        return view
    }

    func updateNSView(_ view: LocalProcessTerminalView, context: Context) {
        // Re-theme on appearance changes; never restart the process.
        applyColors(to: view)
    }

    static func dismantleNSView(_ view: LocalProcessTerminalView, coordinator: ()) {
        view.terminate()
    }

    private func applyColors(to view: LocalProcessTerminalView) {
        view.nativeBackgroundColor = TerminalTheme.background(colorScheme)
        view.nativeForegroundColor = TerminalTheme.foreground(colorScheme)
        view.caretColor = TerminalTheme.foreground(colorScheme)
    }
}

private enum TerminalTheme {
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

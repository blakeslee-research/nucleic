import SwiftUI
import NucleicCore

/// Renders the concrete content for a panel instance, keyed so each panel keeps its
/// own state (terminal process, file selection) across redraws.
struct PanelHost: View {
    let instance: PanelInstance
    let session: Session?

    var body: some View {
        content
            // Re-root (and, for the terminal, restart the shell) when the open chat
            // changes: a new session id forces SwiftUI to rebuild this subtree at the
            // new worktree, rather than reusing the previous chat's process/tree.
            .id(PanelIdentity(instance: instance.id, session: session?.id))
    }

    @ViewBuilder
    private var content: some View {
        switch instance.kind {
        case .fileExplorer:
            FileExplorerPanel(root: session?.worktreePath)
        case .editor:
            EditorPanel()
        case .terminal:
            TerminalPanel(workingDirectory: session?.worktreePath)
        }
    }

    private struct PanelIdentity: Hashable {
        let instance: UUID
        let session: SessionID?
    }
}

/// A framed panel: a title bar (icon, name, drag handle, close button) over its
/// content. The whole title bar is the drag source, so a panel can be dragged to
/// another slot; the × removes it.
struct PanelContainer: View {
    let instance: PanelInstance
    let session: Session?
    let onClose: () -> Void

    @Environment(\.appPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            PanelHost(instance: instance, session: session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.background)
        }
    }

    /// A flat title strip, flush to the pane edges (no rounded card), mirroring the
    /// app's real sidebar tone so the pane reads as window chrome around the chat.
    /// The whole strip is the drag source for moving the pane.
    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: instance.kind.systemImage)
                .font(.caption).foregroundStyle(.secondary)
            Text(instance.kind.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain).foregroundStyle(.tertiary)
            .help("Remove panel")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(AppTheme.sidebar)
        .contentShape(Rectangle())
        .draggable(PanelDrag(instanceID: instance.id, kind: instance.kind)) {
            Label(instance.kind.title, systemImage: instance.kind.systemImage)
                .font(.caption).padding(6)
                .background(AppTheme.surface, in: .rect(cornerRadius: 6))
        }
        .help("Drag to move this panel")
    }
}

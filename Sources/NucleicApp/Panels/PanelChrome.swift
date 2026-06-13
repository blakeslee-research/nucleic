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
    /// When false, the pane drops its title strip and instead reveals move/close
    /// controls on hover — used by the file explorer so it reads like part of the
    /// chat interface rather than a chrome-heavy panel.
    var showsHeader: Bool = true
    let onClose: () -> Void

    @State private var hovering = false

    var body: some View {
        if showsHeader {
            VStack(spacing: 0) {
                header
                Divider()
                content
            }
        } else {
            content
                .overlay(alignment: .topTrailing) {
                    hoverControls.opacity(hovering ? 1 : 0)
                }
                .onHover { hovering = $0 }
        }
    }

    private var content: some View {
        PanelHost(instance: instance, session: session)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppTheme.background)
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
            dragPreview
        }
        .help("Drag to move this panel")
    }

    /// Floating move/close controls for a headerless pane, revealed on hover.
    private var hoverControls: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .draggable(PanelDrag(instanceID: instance.id, kind: instance.kind)) { dragPreview }
                .help("Drag to move this panel")
            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("Remove panel")
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.regularMaterial, in: .capsule)
        .overlay(Capsule().strokeBorder(AppTheme.hairline, lineWidth: 1))
        .padding(6)
    }

    private var dragPreview: some View {
        Label(instance.kind.title, systemImage: instance.kind.systemImage)
            .font(.caption).padding(6)
            .background(AppTheme.surface, in: .rect(cornerRadius: 6))
    }
}

import SwiftUI
import AppKit
import NucleicLiveViews

/// A lazy file tree of the session's worktree. Clicking a file selects it and opens
/// it in any Editor panel (via `FileSelectionStore`); double-clicking also surfaces an
/// Editor in a side column (see `PanelLayoutStore.revealEditor`). Directories load
/// their children on first expand, so even a large repo is cheap to show.
///
/// A peer-owned chat has no worktree here: `remote` reads its host's instead, one
/// directory listing per expand (docs/REMOTE_LIVE_VIEWS.md §8).
struct FileExplorerPanel: View {
    let root: String?
    /// This file-explorer panel's own instance id, so a double-click can place the
    /// editor in the column opposite this one.
    let instanceID: UUID
    var remote: RemoteWorktreeFiles? = nil
    @State private var selection: FileNode?
    @State private var remoteSelection: String?
    @Environment(FileSelectionStore.self) private var fileStore
    @Environment(PanelLayoutStore.self) private var panels

    var body: some View {
        if let root {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    FileTree(
                        node: FileNode(url: URL(fileURLWithPath: root), isDirectory: true),
                        depth: 0, selection: $selection, onOpenInPane: openInPane)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let remote {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    RemoteFileTree(
                        files: remote, path: "", isDirectory: true, depth: 0,
                        selection: $remoteSelection, onOpenInPane: openRemoteInPane)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "folder").font(.largeTitle).foregroundStyle(.tertiary)
                Text("No worktree yet").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Open a file in a dedicated Editor column: load it into the shared selection and
    /// make sure an Editor panel is showing in a side column to display it.
    private func openInPane(_ url: URL) {
        fileStore.open(url)
        panels.revealEditor(forExplorer: instanceID)
    }

    private func openRemoteInPane(_ ref: RemoteFileRef) {
        fileStore.open(ref)
        panels.revealEditor(forExplorer: instanceID)
    }
}

/// A node in the worktree tree. Identity is the path, so SwiftUI keeps expand state
/// stable across redraws.
struct FileNode: Identifiable, Hashable {
    let url: URL
    let isDirectory: Bool
    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

/// One row plus, when expanded, its children. Children are read lazily the first
/// time the row is opened.
private struct FileTree: View {
    let node: FileNode
    let depth: Int
    @Binding var selection: FileNode?
    /// Called when a file is double-clicked, to open it in an Editor column.
    let onOpenInPane: (URL) -> Void

    @State private var expanded = false
    @State private var children: [FileNode]?
    @Environment(FileSelectionStore.self) private var fileStore

    private var isSelected: Bool { selection == node }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            if expanded, let children {
                ForEach(children) { child in
                    FileTree(node: child, depth: depth + 1,
                             selection: $selection, onOpenInPane: onOpenInPane)
                }
            }
        }
        .onAppear {
            // The root folder opens expanded so the tree shows content immediately
            // instead of a single collapsed row.
            if depth == 0, node.isDirectory, children == nil {
                children = Self.loadChildren(of: node.url)
                expanded = true
            }
        }
    }

    private var row: some View {
        Button(action: activate) {
            FileRowLabel(
                name: node.name, isDirectory: node.isDirectory, expanded: expanded,
                depth: depth, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        // Double-clicking a file opens it in a dedicated Editor column; the button's
        // single-click selection still fires first, so a single click keeps just
        // selecting/previewing. Directories ignore the double-click (the single click
        // already toggles them).
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            if !node.isDirectory { onOpenInPane(node.url) }
        })
    }

    private func activate() {
        if node.isDirectory {
            if children == nil { children = Self.loadChildren(of: node.url) }
            withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
        } else {
            selection = node
            // Publish to the shared selection so an Editor panel opens this file too.
            fileStore.open(node.url)
        }
    }

    /// Directories first, then files, each alphabetical (case-insensitive). Hidden
    /// `.`-files are kept (a worktree's `.gitignore` etc. are worth seeing) but the
    /// heavyweight `.git` directory is skipped.
    static func loadChildren(of url: URL) -> [FileNode] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]) else { return [] }
        return contents
            .filter { $0.lastPathComponent != ".git" }
            .map { FileNode(url: $0, isDirectory: (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
    }
}

/// `FileTree` for a worktree on the chat's host: the same rows, each directory listed by the
/// owner the first time it opens. Re-opening a directory lists it again, so a collapsed and
/// re-expanded folder shows what the agent has since written.
private struct RemoteFileTree: View {
    let files: RemoteWorktreeFiles
    /// Worktree-relative; "" is the root.
    let path: String
    let isDirectory: Bool
    let depth: Int
    @Binding var selection: String?
    let onOpenInPane: (RemoteFileRef) -> Void

    @State private var expanded = false
    @State private var children: [FilesListingEntry]?
    @State private var truncated = false
    @State private var loading = false
    @State private var failure: String?
    @Environment(FileSelectionStore.self) private var fileStore

    private var name: String {
        path.isEmpty ? "Worktree" : WorktreeRelativePath.name(of: path)
    }

    private var ref: RemoteFileRef {
        RemoteFileRef(hostID: files.hostID, sessionID: files.sessionID.rawValue, path: path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The root's own row says nothing the header doesn't; show its children directly.
            if depth > 0 { row }
            if expanded || depth == 0 {
                if let children {
                    ForEach(children, id: \.name) { child in
                        RemoteFileTree(
                            files: files, path: WorktreeRelativePath.join(path, child.name),
                            isDirectory: child.isDir, depth: depth + 1,
                            selection: $selection, onOpenInPane: onOpenInPane)
                    }
                    if children.isEmpty { note("Empty folder") }
                    if truncated { note("Showing the first \(children.count) entries.") }
                } else if let failure {
                    note(failure, warning: true)
                } else {
                    // Shown before the first listing starts, not only while it runs: the root
                    // has no row of its own, and an empty view in a LazyVStack is never realized,
                    // so the `.task` below that starts the listing would never fire.
                    note("Listing…", progress: true)
                }
            }
        }
        .task {
            if depth == 0 { await list() }
        }
    }

    private var row: some View {
        Button(action: activate) {
            FileRowLabel(
                name: name, isDirectory: isDirectory, expanded: expanded,
                depth: depth - 1, isSelected: selection == path && !isDirectory)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            if !isDirectory { onOpenInPane(ref) }
        })
    }

    private func activate() {
        if isDirectory {
            withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            if expanded { Task { await list() } }
        } else {
            selection = path
            fileStore.open(ref)
        }
    }

    private func list() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let listing = try await files.list(path)
            children = listing.entries
            truncated = listing.truncated
            failure = nil
        } catch {
            if children == nil { failure = RemoteWorktreeFiles.describe(error) }
        }
    }

    private func note(_ text: String, warning: Bool = false, progress: Bool = false) -> some View {
        HStack(spacing: 5) {
            if progress {
                ProgressView().controlSize(.mini)
            } else if warning {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 10))
            }
            Text(text).font(.caption).lineLimit(2)
        }
        .foregroundStyle(.secondary)
        .padding(.vertical, 4)
        // Level with this directory's children.
        .padding(.leading, CGFloat(depth) * 16 + 10)
    }
}

/// A tree row's face: disclosure chevron, icon, name.
private struct FileRowLabel: View {
    let name: String
    let isDirectory: Bool
    let expanded: Bool
    let depth: Int
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .opacity(isDirectory ? 1 : 0)
            Image(systemName: isDirectory ? "folder" : icon(for: name))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(name).lineLimit(1)
            Spacer(minLength: 0)
        }
        // The chat pane's prose size, so the tree reads as part of the same
        // interface rather than a denser utility panel.
        .font(.system(size: 15))
        .padding(.vertical, 4)
        .padding(.leading, CGFloat(depth) * 16 + 10)
        .padding(.trailing, 8)
        .contentShape(Rectangle())
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(AppTheme.selection)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
            }
        }
    }

    private func icon(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "swift": "swift"
        case "md", "markdown", "txt": "doc.text"
        case "json", "yml", "yaml", "toml", "plist": "curlybraces"
        case "png", "jpg", "jpeg", "gif", "svg", "heic": "photo"
        case "sh", "zsh", "bash": "terminal"
        default: "doc"
        }
    }
}

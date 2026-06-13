import SwiftUI
import AppKit

/// A lazy file tree of the session's worktree with an inline, read-only preview of
/// the selected file. Browsing only — opening/editing happens in the terminal panel
/// or an external editor. Directories load their children on first expand, so even a
/// large repo is cheap to show.
struct FileExplorerPanel: View {
    let root: String?
    @State private var selection: FileNode?

    var body: some View {
        if let root {
            VSplitView {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        FileTree(
                            node: FileNode(url: URL(fileURLWithPath: root), isDirectory: true),
                            depth: 0, selection: $selection)
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120)

                if let selection, !selection.isDirectory {
                    FilePreview(node: selection)
                        .frame(minHeight: 100)
                }
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "folder").font(.largeTitle).foregroundStyle(.tertiary)
                Text("No worktree yet").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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

    @State private var expanded = false
    @State private var children: [FileNode]?
    @Environment(\.appPalette) private var palette

    private var isSelected: Bool { selection == node }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row
            if expanded, let children {
                ForEach(children) { child in
                    FileTree(node: child, depth: depth + 1, selection: $selection)
                }
            }
        }
    }

    private var row: some View {
        Button(action: activate) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .opacity(node.isDirectory ? 1 : 0)
                Image(systemName: node.isDirectory ? "folder" : icon(for: node.name))
                    .font(.system(size: 11))
                    .foregroundStyle(node.isDirectory ? palette.accent : .secondary)
                    .frame(width: 14)
                Text(node.name).font(.system(size: 12)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
            .padding(.leading, CGFloat(depth) * 12 + 6)
            .padding(.trailing, 6)
            .contentShape(Rectangle())
            .background(isSelected ? palette.accent.opacity(0.18) : .clear)
        }
        .buttonStyle(.plain)
    }

    private func activate() {
        if node.isDirectory {
            if children == nil { children = Self.loadChildren(of: node.url) }
            withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
        } else {
            selection = node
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

/// Read-only contents of the selected file. Text is shown verbatim in a monospaced,
/// selectable view; binary or oversized files show a short placeholder instead.
private struct FilePreview: View {
    let node: FileNode

    @State private var content: PreviewContent = .loading

    enum PreviewContent: Equatable {
        case loading
        case text(String)
        case binary(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text").font(.caption).foregroundStyle(.secondary)
                Text(node.name).font(.caption.weight(.medium)).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(AppTheme.surface)
            Divider()
            Group {
                switch content {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .text(let string):
                    ScrollView([.vertical, .horizontal]) {
                        Text(string)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .binary(let note):
                    VStack(spacing: 6) {
                        Image(systemName: "doc.questionmark").font(.title2).foregroundStyle(.tertiary)
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: node.id) { content = Self.load(node.url) }
    }

    /// Reads up to a cap so previewing a huge file never blocks the UI; rejects data
    /// that isn't valid UTF-8 as binary.
    static func load(_ url: URL) -> PreviewContent {
        let cap = 512 * 1024
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return .binary("Couldn't read this file.")
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: cap)) ?? Data()
        guard let string = String(data: data, encoding: .utf8) else {
            return .binary("Binary file — no preview.")
        }
        let truncated = data.count >= cap ? string + "\n\n… (truncated)" : string
        return .text(truncated)
    }
}

import SwiftUI
import AppKit

/// A preview/editor for the file currently selected in the Files explorer. Loads
/// the selection from `FileSelectionStore`, shows it in an editable monospaced
/// view, and writes changes back to disk on Save. Binary or oversized files are
/// shown read-only with a note.
struct EditorPanel: View {
    @Environment(FileSelectionStore.self) private var selection
    @Environment(\.appPalette) private var palette

    /// Largest file we'll load into the editor; bigger files are too heavy for a
    /// `TextEditor` and are reported instead of opened.
    private static let editableCap = 2 * 1024 * 1024

    @State private var loaded: LoadedFile?
    @State private var text = ""
    @State private var status: Status = .empty
    @State private var errorMessage: String?
    @State private var mode: Mode = .edit

    enum Status: Equatable {
        case empty            // nothing selected
        case editing          // text is editable
        case readOnly(String) // binary/oversized — note explains why
    }

    /// For markdown files, the editor can show the raw source or a rendered preview.
    enum Mode { case edit, preview }

    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn"]

    private var isMarkdown: Bool {
        guard let url = loaded?.url else { return false }
        return Self.markdownExtensions.contains(url.pathExtension.lowercased())
    }

    /// The file backing the current editor contents, captured at load time so Save
    /// writes back to the right place even if the selection changes meanwhile.
    struct LoadedFile: Equatable {
        let url: URL
        let original: String
    }

    private var isDirty: Bool {
        guard status == .editing, let loaded else { return false }
        return text != loaded.original
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .task(id: selection.selected) { await load(selection.selected) }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            if let url = loaded?.url ?? selection.selected {
                Image(systemName: "doc.text").font(.caption).foregroundStyle(.secondary)
                Text(url.lastPathComponent).font(.caption.weight(.medium)).lineLimit(1)
                if isDirty {
                    Circle().fill(palette.attention).frame(width: 6, height: 6)
                        .help("Unsaved changes")
                }
            } else {
                Text("Editor").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Spacer()
            if status == .editing {
                if isMarkdown {
                    Picker("", selection: $mode) {
                        Text("Edit").tag(Mode.edit)
                        Text("Preview").tag(Mode.preview)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                }
                Button("Revert") { text = loaded?.original ?? "" }
                    .controlSize(.small).disabled(!isDirty)
                Button("Save") { save() }
                    .controlSize(.small).buttonStyle(.borderedProminent).disabled(!isDirty)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(AppTheme.surface)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch status {
        case .empty:
            placeholder("doc.text.magnifyingglass", "Select a file in the Files panel to open it here.")
        case .readOnly(let note):
            placeholder("doc.questionmark", note)
        case .editing:
            VStack(spacing: 0) {
                if isMarkdown, mode == .preview {
                    ScrollView {
                        MarkdownText(markdown: text)
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(AppTheme.background)
                } else {
                    TextEditor(text: $text)
                        .font(.system(size: 12, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .background(AppTheme.background)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption).foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6).background(palette.danger.opacity(0.85))
                }
            }
        }
    }

    private func placeholder(_ symbol: String, _ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary)
            Text(message)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Load / save

    private func load(_ url: URL?) async {
        errorMessage = nil
        guard let url else {
            loaded = nil; text = ""; status = .empty
            return
        }
        // Don't reload (and lose edits) if the same file is already open.
        if loaded?.url == url { return }

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        if isDir.boolValue {
            loaded = nil; text = ""; status = .empty
            return
        }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int else {
            loaded = nil; status = .readOnly("Couldn't read this file."); return
        }
        if size > Self.editableCap {
            loaded = nil
            status = .readOnly("File is too large to edit (\(size / 1024) KB).")
            return
        }
        guard let data = try? Data(contentsOf: url), let string = String(data: data, encoding: .utf8) else {
            loaded = nil
            status = .readOnly("Binary file — no text preview.")
            return
        }
        loaded = LoadedFile(url: url, original: string)
        text = string
        status = .editing
        // Markdown opens rendered; other files open in the plain editor.
        mode = Self.markdownExtensions.contains(url.pathExtension.lowercased()) ? .preview : .edit
    }

    private func save() {
        guard let loaded else { return }
        do {
            try text.write(to: loaded.url, atomically: true, encoding: .utf8)
            // Reset the baseline so the dirty indicator clears.
            self.loaded = LoadedFile(url: loaded.url, original: text)
            errorMessage = nil
        } catch {
            errorMessage = "Save failed: \(error.localizedDescription)"
        }
    }
}

import SwiftUI
import AppKit
import NucleicCore
import NucleicLiveViews
import HydrangeaProtocol

/// Editing state for the Editor pane, shared via the environment so the pane's
/// header controls (which live in `PanelContainer`) and its body can both drive it.
/// One model backs the workspace's editing — selection is already shared through
/// `FileSelectionStore`, so a single buffer is the right granularity.
///
/// A file in a peer-owned chat's worktree is edited through its host
/// (docs/REMOTE_LIVE_VIEWS.md §8): the host keeps the buffer current while it's clean, and a
/// save names the version the edit started from, so one that would clobber the agent's newer
/// write comes back as a conflict — Reload or Overwrite — instead of silently landing.
@MainActor
@Observable
final class EditorModel {
    enum Status: Equatable {
        case empty            // nothing selected
        case editing          // text is editable
        case readOnly(String) // binary/oversized — note explains why
    }

    /// For markdown files, show the raw source or a rendered preview.
    enum Mode { case edit, preview }

    private(set) var url: URL?
    private(set) var original = ""
    var text = ""
    private(set) var status: Status = .empty
    var mode: Mode = .edit
    var errorMessage: String?

    /// The open remote file, when the selection is one.
    private(set) var remoteRef: RemoteFileRef?
    /// The host's name, for the "on ‹host›" chip.
    private(set) var remoteHostName: String?
    private(set) var remoteDocument: RemoteFileDocument?
    /// The host's copy moved on since the buffer's base, and the buffer has edits of its own.
    private(set) var remoteChanged = false
    /// The last save found the host's copy changed; nothing was written.
    private(set) var conflict = false
    private(set) var saving = false
    /// The hash of the host's version the buffer was loaded from — what a save names as its base.
    @ObservationIgnored private var remoteBase: String?
    @ObservationIgnored private var appliedRevision = 0
    @ObservationIgnored private var remoteTask: Task<Void, Never>?
    @ObservationIgnored private var remoteHolders = 0

    /// Largest file we'll load into the editor; bigger files are too heavy for a
    /// `TextEditor` and are reported instead of opened.
    private static let editableCap = 2 * 1024 * 1024
    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn"]

    /// The open file's path, local or on the host — what the markdown and syntax checks read.
    private var fileURL: URL? {
        url ?? remoteRef.map { URL(fileURLWithPath: $0.path) }
    }

    var isMarkdown: Bool {
        guard let fileURL else { return false }
        return Self.markdownExtensions.contains(fileURL.pathExtension.lowercased())
    }
    /// Syntax rules for the open file, derived from its extension (`.plain` when
    /// unknown). Drives the editor's coloring.
    var language: LanguageSyntax { LanguageSyntax.forFile(fileURL) }
    var isEditing: Bool { status == .editing }
    var isDirty: Bool { status == .editing && text != original }
    var isRemote: Bool { remoteRef != nil }
    /// A remote file saves only while the host says this device may write it and the view is up.
    var canSave: Bool { isDirty && (!isRemote || remoteDocument?.isWritable == true) }
    /// Why the host's copy can't be shown or saved right now, if it can't.
    var remoteNotice: String? {
        switch remoteDocument?.phase {
        case .reconnecting: "Reconnecting to \(remoteHostName ?? "the host")…"
        case .unavailable(let reason): reason
        default: nil
        }
    }

    /// Show `target`. For a remote file this also keeps the host's view open for as long as the
    /// calling task — an Editor panel's `.task` — runs; the last panel to leave closes it.
    func show(_ target: FileSelectionStore.Target?, store: AppStore) async {
        switch target {
        case .local(let url):
            load(url)
        case nil:
            load(nil)
        case .remote(let ref):
            guard let files = store.remoteWorktreeFiles(for: SessionID(rawValue: ref.sessionID)),
                files.hostID == ref.hostID
            else {
                load(nil)
                return
            }
            if remoteRef != ref {
                beginRemote(ref, document: files.document(
                    ref.path, maxBytes: Self.editableCap),
                    hostName: store.remoteHostName(ref.hostID))
            }
            holdRemote(ref)
            await Self.untilCancelled()
            releaseRemote(ref)
        }
    }

    /// Load the file at `newURL`. A no-op if that file is already open, so reloads
    /// don't clobber in-progress edits.
    func load(_ newURL: URL?) {
        errorMessage = nil
        if remoteRef != nil { endRemote() }
        guard let newURL else { reset(.empty); return }
        if url == newURL { return }

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: newURL.path, isDirectory: &isDir)
        if isDir.boolValue { reset(.empty); return }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: newURL.path),
              let size = attrs[.size] as? Int else {
            url = newURL; reset(.readOnly("Couldn't read this file.")); return
        }
        if size > Self.editableCap {
            url = newURL; reset(.readOnly("File is too large to edit (\(size / 1024) KB).")); return
        }
        // Round 6j (F-1, H3-D200): the file is read by the bounded, non-blocking, regular-file-only reader. A FIFO an agent
        // named `README.md` is refused before it is opened (`Data(contentsOf:)` waited for a writer on the main thread).
        let data: Data
        do {
            data = try HostFileReads.readRegularFile(atPath: newURL.path, limit: Self.editableCap)
        } catch {
            url = newURL
            if HostFileReads.isNotRegular(error) {
                reset(.readOnly(HostWriteTexts.editorNotARegularFile))
            } else {
                reset(.readOnly("Couldn't read this file."))
            }
            return
        }
        guard let string = String(data: data, encoding: .utf8) else {
            url = newURL; reset(.readOnly("Binary file — no text preview.")); return
        }
        url = newURL
        original = string
        text = string
        status = .editing
        mode = isMarkdown ? .preview : .edit
    }

    func revert() { text = original }

    func save() {
        guard status == .editing else { return }
        if isRemote {
            guard canSave else { return }
            Task { await saveRemote(force: false) }
            return
        }
        guard let url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            original = text
            errorMessage = nil
        } catch {
            errorMessage = "Save failed: \(error.localizedDescription)"
        }
    }

    /// After a conflict: write this buffer over the host's newer copy.
    func overwrite() {
        Task { await saveRemote(force: true) }
    }

    /// Drop the buffer's edits for the host's current copy.
    func reloadRemote() {
        guard let remoteDocument else { return }
        conflict = false
        remoteChanged = false
        errorMessage = nil
        appliedRevision = 0
        adopt(remoteDocument, discardingEdits: true)
    }

    private func reset(_ status: Status) {
        original = ""; text = ""; self.status = status
        if case .empty = status { url = nil }
    }

    // MARK: - Remote

    private func beginRemote(_ ref: RemoteFileRef, document: RemoteFileDocument, hostName: String?) {
        endRemote()
        url = nil
        reset(.readOnly("Opening \(ref.name) on \(hostName ?? "the host")…"))
        errorMessage = nil
        remoteRef = ref
        remoteHostName = hostName
        remoteDocument = document
        document.onUpdate = { [weak self, weak document] in
            guard let self, let document, self.remoteDocument === document else { return }
            self.adopt(document, discardingEdits: false)
        }
    }

    private func endRemote() {
        remoteTask?.cancel()
        remoteTask = nil
        remoteHolders = 0
        remoteDocument?.onUpdate = nil
        remoteDocument = nil
        remoteRef = nil
        remoteHostName = nil
        remoteBase = nil
        appliedRevision = 0
        remoteChanged = false
        conflict = false
        saving = false
    }

    private func holdRemote(_ ref: RemoteFileRef) {
        guard remoteRef == ref, let remoteDocument else { return }
        remoteHolders += 1
        if remoteTask == nil {
            remoteTask = Task { await remoteDocument.run() }
        }
    }

    private func releaseRemote(_ ref: RemoteFileRef) {
        // A panel that moved on to another file already ended this one.
        guard remoteRef == ref else { return }
        remoteHolders = max(0, remoteHolders - 1)
        if remoteHolders == 0 {
            remoteTask?.cancel()
            remoteTask = nil
        }
    }

    /// Take the host's latest version into the buffer: always while it's clean, never over edits
    /// (which instead learn the host moved on).
    private func adopt(_ document: RemoteFileDocument, discardingEdits: Bool) {
        guard document.revision != appliedRevision, let header = document.header else { return }
        appliedRevision = document.revision
        let host = remoteHostName ?? "the host"
        if isDirty && !discardingEdits {
            remoteChanged = true
            return
        }
        if header.missing == true {
            reset(.readOnly("This file no longer exists on \(host)."))
            remoteBase = nil
            return
        }
        if header.isBinary {
            reset(.readOnly("Binary file — no text preview."))
            return
        }
        if header.truncated {
            reset(.readOnly("File is too large to edit (\(header.size / 1024) KB)."))
            return
        }
        guard let string = document.text else {
            reset(.readOnly("Couldn't read this file."))
            return
        }
        let first = status != .editing
        original = string
        text = string
        remoteBase = header.sha256
        remoteChanged = false
        status = .editing
        if first { mode = isMarkdown ? .preview : .edit }
    }

    private func saveRemote(force: Bool) async {
        guard let remoteDocument, !saving else { return }
        saving = true
        defer { saving = false }
        let content = text
        let result = await remoteDocument.save(Data(content.utf8), base: remoteBase, force: force)
        // The file changed under a save still in flight; its answer is for a buffer that's gone.
        guard self.remoteDocument === remoteDocument else { return }
        switch result.result {
        case .ok:
            original = content
            remoteBase = result.sha256
            remoteChanged = false
            conflict = false
            errorMessage = nil
        case .conflict:
            conflict = true
            errorMessage = "\(remoteHostName ?? "The host") has a newer copy of this file. Reload it, or overwrite it with yours."
        case .failed:
            errorMessage = "Save failed: \(result.message ?? "the host couldn't write the file.")"
        }
    }

    private static func untilCancelled() async {
        let (never, continuation) = AsyncStream<Void>.makeStream()
        for await _ in never {}
        continuation.finish()
    }
}

/// A preview/editor for the file currently selected in the Files explorer. The
/// title and the Edit/Preview/Revert/Save controls live in the pane header
/// (`EditorHeaderControls`); this view is just the text/preview surface.
struct EditorPanel: View {
    @Environment(EditorModel.self) private var editor
    @Environment(FileSelectionStore.self) private var selection
    @Environment(AppStore.self) private var store
    @AppStorage(ColorVisionMode.storageKey) private var colorVisionRaw = ColorVisionMode.standard.rawValue

    private var colorVision: ColorVisionMode {
        ColorVisionMode(rawValue: colorVisionRaw) ?? .standard
    }

    var body: some View {
        content
            .task(id: selection.target) { await editor.show(selection.target, store: store) }
    }

    @ViewBuilder
    private var content: some View {
        @Bindable var editor = editor
        switch editor.status {
        case .empty:
            placeholder("doc.text.magnifyingglass", "Select a file in the Files panel to open it here.")
        case .readOnly(let note):
            // Before the host's first version lands, its failure is the better explanation.
            placeholder("doc.questionmark", editor.remoteNotice ?? note)
        case .editing:
            VStack(spacing: 0) {
                if let notice = editor.remoteNotice {
                    banner(notice, tint: Color.gray.opacity(0.85))
                }
                if editor.remoteChanged, !editor.conflict {
                    banner(
                        "\(editor.remoteHostName ?? "The host") changed this file since you started editing.",
                        tint: Color.orange.opacity(0.85), resolves: true)
                }
                if editor.isMarkdown, editor.mode == .preview {
                    ScrollView {
                        MarkdownText(markdown: editor.text)
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(AppTheme.background)
                } else {
                    CodeEditorView(text: $editor.text, language: editor.language,
                                   colorVision: colorVision)
                        .background(AppTheme.background)
                }
                if let errorMessage = editor.errorMessage {
                    banner(errorMessage, tint: Color.red.opacity(0.85), resolves: editor.conflict)
                }
            }
        }
    }

    /// A strip over or under the text. `resolves` adds the host-copy choices: Reload, and after
    /// a refused save, Overwrite.
    private func banner(_ message: String, tint: Color, resolves: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(message)
                .font(.caption).foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
            if resolves {
                Button("Reload") { editor.reloadRemote() }
                    .controlSize(.small)
                if editor.conflict {
                    Button("Overwrite") { editor.overwrite() }
                        .controlSize(.small)
                }
            }
        }
        .padding(6).background(tint)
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
}

/// Icon controls for the Editor pane's header: a markdown preview toggle, an
/// unsaved-changes dot, and Revert/Save. Reads the shared `EditorModel`, so it
/// works from inside the `PanelContainer` header.
struct EditorHeaderControls: View {
    @Environment(EditorModel.self) private var editor
    @Environment(\.appPalette) private var palette

    var body: some View {
        if editor.isEditing {
            HStack(spacing: 4) {
                if editor.isRemote {
                    // The buffer is the host's file, not a copy on this Mac.
                    Image(systemName: "network")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .help("Editing \(editor.remoteHostName ?? "the host")'s copy")
                }
                if editor.isMarkdown {
                    // Show the mode the button will switch *to*: a pencil to go edit
                    // the source, an eye to see the rendered preview.
                    iconButton(
                        editor.mode == .preview ? "pencil" : "eye",
                        help: editor.mode == .preview ? "Edit source" : "Preview rendered markdown",
                        tint: .secondary
                    ) {
                        editor.mode = editor.mode == .preview ? .edit : .preview
                    }
                }
                if editor.isDirty {
                    Circle().fill(palette.attention).frame(width: 6, height: 6)
                        .help("Unsaved changes")
                }
                iconButton("arrow.uturn.backward", help: "Revert changes",
                           tint: .secondary, disabled: !editor.isDirty) { editor.revert() }
                if editor.saving {
                    ProgressView().controlSize(.mini).frame(width: 24, height: 24)
                } else {
                    iconButton("internaldrive",
                               help: editor.isRemote && editor.remoteDocument?.header?.writable == false
                                   ? "\(editor.remoteHostName ?? "The host") lets this device view this file, not edit it"
                                   : "Save",
                               tint: editor.canSave ? palette.accent : .secondary,
                               disabled: !editor.canSave) { editor.save() }
                }
            }
        }
    }

    private func iconButton(
        _ systemName: String, help: String, tint: Color,
        disabled: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13))
                // A roomy, fully-clickable target around the small glyph.
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint)
        .disabled(disabled)
        .help(help)
    }
}

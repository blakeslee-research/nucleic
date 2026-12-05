import SwiftUI
import NucleicLiveViews
import HydrangeaProtocol

/// The chat's worktree on its Mac — the phone's copy of the Mac's Files and Editor panels
/// (docs/REMOTE_LIVE_VIEWS.md §8). Each directory is listed when it's pushed (pull to list it
/// again); a file opens live, so an agent's write shows up while it's on screen, and a save that
/// would clobber a newer write comes back as a conflict to resolve rather than landing.
struct FilesLiveSheet: View {
    let files: RemoteWorktreeFiles
    let hostName: String?
    /// The chat the files belong to — keys the hoisted folder path and unsaved edits, so moving
    /// between the sheet and the side pane (a fold / unfold) reopens in place.
    let sessionID: SessionID?
    /// A sheet carries its own Done; the side pane's header has Close instead.
    let showsDone: Bool
    @State private var path: [FilesRoute]

    init(files: RemoteWorktreeFiles, hostName: String?, sessionID: SessionID? = nil, showsDone: Bool = true) {
        self.files = files
        self.hostName = hostName
        self.sessionID = sessionID
        self.showsDone = showsDone
        _path = State(initialValue: sessionID.map { ChatViewStateStore.shared.chat($0).filesPath } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            FilesDirectoryView(files: files, path: "", hostName: hostName)
                .navigationDestination(for: FilesRoute.self) { route in
                    switch route {
                    case .directory(let path):
                        FilesDirectoryView(files: files, path: path, hostName: hostName)
                    case .file(let path):
                        FileDocumentView(files: files, path: path, hostName: hostName, sessionID: sessionID)
                    }
                }
                .toolbar {
                    if showsDone {
                        ToolbarItem(placement: .primaryPinned) { PanelDoneButton() }
                            .primaryActionPriority()
                    }
                }
        }
        .onChange(of: path) { _, new in
            if let sessionID { ChatViewStateStore.shared.chat(sessionID).filesPath = new }
        }
    }
}

enum FilesRoute: Hashable {
    case directory(String)
    case file(String)
}

/// One directory's children, folders first.
private struct FilesDirectoryView: View {
    let files: RemoteWorktreeFiles
    let path: String
    let hostName: String?

    @State private var listing: FilesListing?
    @State private var failure: String?

    var body: some View {
        List {
            if let listing {
                Section {
                    ForEach(listing.entries, id: \.name) { entry in
                        let child = WorktreeRelativePath.join(path, entry.name)
                        NavigationLink(value: entry.isDir ? FilesRoute.directory(child) : .file(child)) {
                            row(entry)
                        }
                    }
                } footer: {
                    if listing.truncated {
                        Text("Showing the first \(listing.entries.count) entries.")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if let failure, listing == nil {
                ContentUnavailableView(
                    "Can't list this folder", systemImage: "exclamationmark.triangle",
                    description: Text(failure))
            } else if listing == nil {
                ProgressView()
            } else if listing?.entries.isEmpty == true {
                ContentUnavailableView("Empty folder", systemImage: "folder")
            }
        }
        .navigationTitle(path.isEmpty ? "Files" : WorktreeRelativePath.name(of: path))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func row(_ entry: FilesListingEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isDir ? "folder" : "doc")
                .foregroundStyle(entry.isDir ? Palette.accent : .secondary)
                .frame(width: 22)
            Text(entry.name).lineLimit(1)
            Spacer(minLength: 0)
            if !entry.isDir, let size = entry.size {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func load() async {
        do {
            listing = try await files.list(path)
            failure = nil
        } catch is CancellationError {
        } catch {
            failure = RemoteWorktreeFiles.describe(error)
        }
    }
}

/// One file, live. Edits stay local until Save; while the buffer is clean it follows the Mac's
/// copy, and once it has edits it only notes that the Mac's copy moved on.
private struct FileDocumentView: View {
    let path: String
    let hostName: String?

    @State private var document: RemoteFileDocument
    @State private var text = ""
    @State private var original = ""
    /// The hash of the Mac's version the buffer was loaded from — what a save names as its base.
    @State private var base: String?
    @State private var loaded = false
    @State private var appliedRevision = 0
    @State private var remoteChanged = false
    @State private var conflict = false
    @State private var saving = false
    @State private var saveError: String?
    @Environment(\.scenePhase) private var scenePhase
    /// The chat the file belongs to: unsaved edits are parked in `ChatViewStateStore` under it, so
    /// the editor survives the sheet ⇄ side-pane move (and a fold / unfold remount).
    private let sessionID: SessionID?
    /// Edits carried in from a previous mount, applied once over the first copy the Mac sends.
    @State private var carriedEdit: String?

    init(files: RemoteWorktreeFiles, path: String, hostName: String?, sessionID: SessionID? = nil) {
        self.path = path
        self.hostName = hostName
        self.sessionID = sessionID
        _document = State(initialValue: files.document(path, maxBytes: FilesViewParams.maxBytesCeiling))
        _carriedEdit = State(initialValue: sessionID.flatMap {
            ChatViewStateStore.shared.chat($0).fileEdits[path]
        })
    }

    private var host: String { hostName ?? "the Mac" }
    private var isDirty: Bool { loaded && text != original }
    private var canSave: Bool { isDirty && document.isWritable && !saving }

    var body: some View {
        content
            .navigationTitle(WorktreeRelativePath.name(of: path))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryPinned) {
                    if saving {
                        ProgressView()
                    } else if document.header?.writable == true {
                        Button { Task { await save(force: false) } } label: {
                            Label("Save", systemImage: "square.and.arrow.down")
                        }
                        .disabled(!canSave)
                    }
                }
                .primaryActionPriority()
            }
            // Park unsaved edits so a presentation change doesn't lose them.
            .onChange(of: text) { _, _ in rememberEdit() }
            .onChange(of: original) { _, _ in rememberEdit() }
            .task(id: scenePhase == .active) {
                guard scenePhase == .active else { return }
                await document.run()
            }
            .onChange(of: document.revision, initial: true) { adopt(discardingEdits: false) }
            .alert("\(host) has a newer copy", isPresented: $conflict) {
                Button("Reload", role: .destructive) { reload() }
                Button("Overwrite") { Task { await save(force: true) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The file changed on \(host) after you started editing. Reload drops your edits; Overwrite replaces \(host)'s copy with yours.")
            }
    }

    @ViewBuilder
    private var content: some View {
        if let unavailable = unavailableReason {
            ContentUnavailableView(
                "Can't show this file", systemImage: "doc.questionmark",
                description: Text(unavailable))
        } else if !loaded {
            ProgressView()
        } else {
            VStack(spacing: 0) {
                if let notice { banner(notice.text, tint: notice.tint, offersReload: notice.offersReload) }
                if document.header?.writable == true {
                    TextEditor(text: $text)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .scrollDismissesKeyboard(.interactively)
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(text)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize()
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    /// Why nothing can be shown: the view failed, or the file isn't text the phone can edit.
    private var unavailableReason: String? {
        if case .unavailable(let reason) = document.phase, !loaded { return reason }
        guard let header = document.header else { return nil }
        if header.missing == true, !isDirty { return "This file no longer exists on \(host)." }
        if header.isBinary { return "Binary file — no text preview." }
        return nil
    }

    private var notice: (text: String, tint: Color, offersReload: Bool)? {
        if let saveError { return (saveError, Palette.danger, false) }
        if remoteChanged { return ("\(host) changed this file since you started editing.", Palette.attention, true) }
        switch document.phase {
        case .reconnecting: return ("Reconnecting to \(host)…", .secondary, false)
        case .unavailable(let reason): return (reason, Palette.attention, false)
        default: break
        }
        if document.header?.truncated == true {
            return ("Showing the start of a large file; it can't be edited here.", .secondary, false)
        }
        if document.header?.writable == false {
            return ("View only — this device can't edit files on \(host).", .secondary, false)
        }
        return nil
    }

    private func banner(_ message: String, tint: Color, offersReload: Bool) -> some View {
        HStack(spacing: 8) {
            Text(message).font(.caption).foregroundStyle(tint)
                .frame(maxWidth: .infinity, alignment: .leading)
            if offersReload {
                Button("Reload") { reload() }.font(.caption.weight(.semibold))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.bar)
    }

    /// Take the Mac's latest version: always while the buffer is clean, never over edits.
    private func adopt(discardingEdits: Bool) {
        guard document.revision != appliedRevision, let header = document.header else { return }
        appliedRevision = document.revision
        if isDirty && !discardingEdits {
            remoteChanged = true
            return
        }
        let latest = document.text ?? ""
        text = latest
        original = latest
        base = header.missing == true ? nil : header.sha256
        remoteChanged = false
        loaded = true
        // Edits carried from a previous mount of this file's editor (once): the buffer comes back
        // dirty against the Mac's current copy, exactly as the user left it.
        if let carried = carriedEdit {
            carriedEdit = nil
            if carried != latest, header.writable == true { text = carried }
        }
    }

    private func rememberEdit() {
        guard let sessionID, loaded else { return }
        let chat = ChatViewStateStore.shared.chat(sessionID)
        if isDirty { chat.fileEdits[path] = text } else { chat.fileEdits[path] = nil }
    }

    private func reload() {
        appliedRevision = 0
        saveError = nil
        adopt(discardingEdits: true)
    }

    private func save(force: Bool) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        let content = text
        let result = await document.save(Data(content.utf8), base: base, force: force)
        switch result.result {
        case .ok:
            original = content
            base = result.sha256
            remoteChanged = false
            saveError = nil
        case .conflict:
            conflict = true
        case .failed:
            saveError = "Save failed: \(result.message ?? "\(host) couldn't write the file.")"
        }
    }
}

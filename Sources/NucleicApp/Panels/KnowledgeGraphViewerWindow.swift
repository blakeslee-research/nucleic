import SwiftUI
import AppKit
import NucleicCore

/// The **Knowledge Graph** viewer — a standalone window over one project's knowledge graph
/// (docs/KNOWLEDGE_GRAPH.md).
///
/// The graph has always been a machine the agent operates and a person never sees: four MCP tools,
/// one SQLite file per project, and no way to look at what accumulated in it short of asking an
/// agent to search on your behalf. This window is the review surface §10 said the graph would need
/// — it browses every entity as a list or a node canvas, shows an entity's observations, relations
/// and anchors *with the session that wrote them*, and exposes the full edit vocabulary so a wrong
/// fact can be corrected or dropped by the person who noticed it.
///
/// One window per project rather than one per app (unlike the Hydrangea Mesh Viewer): the graph is
/// per-project, and comparing two projects' graphs side by side is a reasonable thing to want.
@MainActor
final class KnowledgeGraphViewerWindowController: NSObject, NSWindowDelegate {
    static let shared = KnowledgeGraphViewerWindowController()

    /// Live windows by project. The dictionary *is* the "already open?" check — reopening a
    /// project's viewer refocuses its window instead of stacking a second one on it.
    private var windows: [ProjectID: NSWindow] = [:]

    private override init() { super.init() }

    /// Open (or refocus) the viewer for one project. A no-op for a project with no graph — the
    /// ephemeral Scratch pseudo-project — which is also why the entry points hide the button there.
    func open(store: AppStore, project: Project) {
        guard store.hasKnowledgeGraph(project.id) else { return }
        if let window = windows[project.id] {
            window.guardedMakeKeyAndOrderFront()
            return
        }
        // No minimum width here: the view sets the window's own `contentMinSize`, because the floor
        // depends on which reading is showing (see `KnowledgeGraphViewMode.minimumContentWidth`).
        let content = KnowledgeGraphViewerView(projectID: project.id)
            .environment(store)
            .frame(minHeight: 520)
        let height = min(760, NSScreen.main?.visibleFrame.height ?? 760)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: height),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Knowledge"
        window.contentViewController = NSHostingController(rootView: content)
        window.isReleasedWhenClosed = false
        window.delegate = self
        if let visibleFrame = NSScreen.main?.visibleFrame {
            // Center in the *usable* display area, then cascade additional project windows. Fit the
            // complete AppKit frame after both operations: `contentRect` excludes the title bar,
            // and AppKit's generic `constrainFrameRect` only guarantees that enough chrome remains
            // reachable — neither one guarantees that the whole viewer is visible.
            let step = CGFloat(windows.count) * 26
            var frame = window.frame
            frame.origin = NSPoint(
                x: visibleFrame.midX - frame.width / 2 + step,
                y: visibleFrame.midY - frame.height / 2 - step)
            window.setFrame(
                KnowledgeViewerWindowGeometry.fitting(frame, in: visibleFrame),
                display: false)
        } else {
            window.center()
        }
        window.guardedMakeKeyAndOrderFront()
        windows[project.id] = window
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== closing }
    }
}

/// Geometry shared by initial placement and mode-driven resizing. AppKit's own window constraint
/// deliberately permits most of a window to remain off-screen as long as its title bar is
/// recoverable; the Knowledge viewer needs the stronger invariant that its entire frame is visible.
enum KnowledgeViewerWindowGeometry {
    static func fitting(_ frame: NSRect, in visibleFrame: NSRect) -> NSRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }

        var fitted = frame
        fitted.size.width = min(fitted.width, visibleFrame.width)
        fitted.size.height = min(fitted.height, visibleFrame.height)
        fitted.origin.x = min(
            max(fitted.origin.x, visibleFrame.minX), visibleFrame.maxX - fitted.width)
        fitted.origin.y = min(
            max(fitted.origin.y, visibleFrame.minY), visibleFrame.maxY - fitted.height)
        return fitted
    }
}

// MARK: - Model

/// The viewer's state and every read/write it makes.
///
/// A model rather than a pile of `@State` because the window has one job the views can't each do
/// separately: keep a polled snapshot, a selected entity's full record, and the layout of the
/// canvas consistent with each other across a refresh that can land at any moment — including one
/// that lands right after the inspector deleted the thing being displayed.
@MainActor
@Observable
final class KnowledgeGraphViewerModel {
    let projectID: ProjectID

    private(set) var snapshot = KnowledgeGraphSnapshot()
    /// Canvas positions for `snapshot`, recomputed only when the snapshot actually changed.
    private(set) var positions: [String: KnowledgeGraphPoint] = [:]
    /// The selected entity in full, or nil when nothing is selected (or the selection just went
    /// away under us).
    private(set) var record: KnowledgeEntityRecord?
    private(set) var selection: String?
    /// Set when a read threw. The store is a local SQLite file, so this is rare and worth showing
    /// rather than swallowing — a corrupt or unreadable graph should say so, not look empty.
    private(set) var loadError: String?
    /// The outcome of the last write, shown in the status bar until the next one.
    private(set) var status: KnowledgeGraphWriteStatus?
    private(set) var isLoaded = false
    private(set) var isWriting = false

    /// Session id → chat title, for provenance labels. Sessions get deleted while their
    /// observations live on, so a missing entry is normal and falls back to the raw id.
    private(set) var sessionTitles: [String: String] = [:]

    var query = ""
    /// nil = every type. `""` is a real value (the untyped bucket), so this has to be an Optional
    /// rather than an empty-string sentinel.
    var typeFilter: String?

    init(projectID: ProjectID) {
        self.projectID = projectID
    }

    /// The entities the list shows, and the ones the canvas draws at full strength.
    func filteredNodes(sort: KnowledgeGraphSort) -> [KnowledgeGraphSnapshot.Node] {
        KnowledgeGraphFilter.apply(
            to: snapshot.nodes, query: query, type: typeFilter, sort: sort)
    }

    /// Every relation type this graph already uses, for the inspector's type menu. Read off the
    /// edges rather than kept as a column: the store has no relation-type table, and the snapshot
    /// already carries every edge the canvas draws.
    var relationTypes: [String] {
        Array(Set(snapshot.edges.map(\.type)))
    }

    /// Whether a node passes the current filter — the canvas dims the rest rather than removing
    /// them, so typing in the filter field doesn't reshuffle the layout under the pointer.
    func matchesFilter(_ node: KnowledgeGraphSnapshot.Node) -> Bool {
        KnowledgeGraphFilter.matches(
            node, tokens: KnowledgeGraphFilter.tokens(query), type: typeFilter)
    }

    func select(_ name: String?, using store: AppStore) async {
        selection = name
        record = nil
        guard name != nil else { return }
        await loadRecord(using: store)
    }

    /// Re-read the graph. Called by the poll loop, the refresh button, and after every write.
    func refresh(using store: AppStore) async {
        do {
            let fresh = try await store.knowledgeGraphSnapshot(for: projectID)
            loadError = nil
            // Assign only on a real change: `@Observable` notifies on every set, and a 2s poll
            // that reassigns an identical snapshot would re-render the canvas forever.
            if fresh != snapshot {
                snapshot = fresh
                positions = await Self.layout(fresh)
            }
            // The selection can vanish between polls — another session deleted or renamed it, or
            // this window did. Drop it rather than showing a record for something that is gone.
            if let selection, !fresh.nodes.contains(where: { $0.name == selection }) {
                self.selection = nil
                record = nil
            }
            await loadRecord(using: store)
            await loadSessionTitles(using: store)
            isLoaded = true
        } catch {
            loadError = error.localizedDescription
            isLoaded = true
        }
    }

    private func loadRecord(using store: AppStore) async {
        guard let selection else { return }
        do {
            let fresh = try await store.knowledgeEntityRecord(for: projectID, name: selection)
            if fresh != record { record = fresh }
            if fresh == nil { self.selection = nil }
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// Titles for the sessions named in provenance, fetched only when one turns up that we can't
    /// already name — the session list is a database read and this runs on every poll.
    private func loadSessionTitles(using store: AppStore) async {
        var wanted = Set(snapshot.edges.compactMap(\.createdBySession))
        wanted.formUnion(record?.observations.compactMap(\.createdBySession) ?? [])
        wanted.formUnion(record?.relations.compactMap(\.createdBySession) ?? [])
        guard !wanted.isSubset(of: Set(sessionTitles.keys)) else { return }
        let sessions = await store.sessions(for: projectID)
        var titles: [String: String] = [:]
        for session in sessions { titles[session.id.rawValue] = session.title }
        // Keep what we already knew: a session deleted since we first named it should keep its
        // label rather than reverting to a raw id.
        sessionTitles = sessionTitles.merging(titles) { _, new in new }
    }

    /// The human label for a provenance stamp. Nil means "written outside a session", which is
    /// what this window's own edits record.
    func sessionLabel(_ id: String?) -> String {
        guard let id else { return "manual edit" }
        return sessionTitles[id] ?? "chat \(id.prefix(8))"
    }

    // MARK: Writes

    /// Applies edit operations, reports the per-operation outcomes, and re-reads.
    ///
    /// `edit` runs one transaction per operation and never abandons the batch on a failure, so the
    /// status this shows is a tally, not a single ok/failed — a stale observation id in a batch of
    /// three should not look like all three were lost.
    func apply(_ operations: [KnowledgeEditOperation], using store: AppStore) async {
        guard !operations.isEmpty else { return }
        isWriting = true
        defer { isWriting = false }
        do {
            let result = try await store.applyKnowledgeEdit(
                for: projectID, operations: operations)
            status = .init(result: result)
        } catch {
            status = .failure(error.localizedDescription)
        }
        await refresh(using: store)
    }

    /// Applies an add, then selects what it created so the new entity is in front of you.
    func add(_ request: KnowledgeAddRequest, using store: AppStore, select selectName: String? = nil)
        async
    {
        isWriting = true
        defer { isWriting = false }
        do {
            let result = try await store.addKnowledge(for: projectID, request: request)
            status = .init(result: result)
        } catch {
            status = .failure(error.localizedDescription)
        }
        if let selectName { selection = selectName }
        await refresh(using: store)
    }

    /// A rename moves the selection with the entity, so the inspector doesn't blank out on the
    /// refresh that follows.
    func rename(from oldName: String, to newName: String, using store: AppStore) async {
        await apply([.renameEntity(name: oldName, newName: newName)], using: store)
        guard status?.isEntirelyApplied == true else { return }
        selection = newName
        await loadRecord(using: store)
    }

    /// A merge leaves the survivor selected, since that is where everything the source held has just
    /// gone — and the source is about to disappear from the list under the refresh.
    func merge(_ source: String, into target: String, using store: AppStore) async {
        await apply([.mergeEntities(source: source, into: target)], using: store)
        guard status?.isEntirelyApplied == true else { return }
        selection = target
        await loadRecord(using: store)
    }

    func clearStatus() { status = nil }

    /// Layout is O(N²) per pass; run it off the main actor so a large graph doesn't stall the
    /// window on every change.
    private static func layout(_ snapshot: KnowledgeGraphSnapshot)
        async -> [String: KnowledgeGraphPoint]
    {
        await Task.detached(priority: .userInitiated) {
            KnowledgeGraphLayout.positions(for: snapshot)
        }.value
    }
}

/// What the status bar says about the last write.
struct KnowledgeGraphWriteStatus: Equatable {
    var message: String
    var isError: Bool
    /// True when every requested operation applied — the rename flow checks it before moving the
    /// selection onto a name that might not exist.
    var isEntirelyApplied: Bool

    static func failure(_ message: String) -> Self {
        .init(message: message, isError: true, isEntirelyApplied: false)
    }

    init(message: String, isError: Bool, isEntirelyApplied: Bool) {
        self.message = message
        self.isError = isError
        self.isEntirelyApplied = isEntirelyApplied
    }

    /// Edits report per operation. Show the failures verbatim — "no observation with id 99" is the
    /// whole diagnosis — and summarize the successes.
    init(result: KnowledgeEditResult) {
        let failures = result.outcomes.compactMap { outcome -> String? in
            if case .failed(let reason) = outcome { return reason }
            return nil
        }
        isEntirelyApplied = failures.isEmpty && !result.outcomes.isEmpty
        isError = !failures.isEmpty
        if failures.isEmpty {
            message = result.appliedCount == 1
                ? result.outcomes.first.flatMap { outcome -> String? in
                    if case .applied(let description) = outcome { return description }
                    return nil
                } ?? "Applied."
                : "Applied \(result.appliedCount) changes."
        } else {
            let lead = result.appliedCount > 0 ? "Applied \(result.appliedCount); " : ""
            message = lead + failures.joined(separator: "; ")
        }
    }

    init(result: KnowledgeAddResult) {
        isError = false
        isEntirelyApplied = true
        var parts: [String] = []
        if !result.createdEntities.isEmpty {
            parts.append("created \(result.createdEntities.joined(separator: ", "))")
        }
        if !result.autoCreatedEntities.isEmpty {
            parts.append("auto-created \(result.autoCreatedEntities.joined(separator: ", "))")
        }
        if result.addedObservations > 0 { parts.append("\(result.addedObservations) observation(s)") }
        if result.addedRelations > 0 { parts.append("\(result.addedRelations) relation(s)") }
        if result.addedAnchors > 0 { parts.append("\(result.addedAnchors) anchor(s)") }
        let skipped = result.skippedDuplicateObservations + result.skippedDuplicateRelations
        if skipped > 0 { parts.append("\(skipped) duplicate(s) skipped") }
        message = parts.isEmpty ? "Nothing to add." : "Added " + parts.joined(separator: ", ") + "."
    }
}

// MARK: - View modes

/// Which reading of the graph is showing. Remembered across window opens, like the mesh viewer's.
enum KnowledgeGraphViewMode: String, CaseIterable {
    case list, graph

    static let storageKey = "nucleic.knowledgeViewer.mode"

    var label: String {
        switch self {
        case .list: "List"
        case .graph: "Graph"
        }
    }

    var symbol: String {
        switch self {
        case .list: "list.bullet"
        case .graph: "point.3.filled.connected.trianglepath.dotted"
        }
    }

    /// How narrow the browser side of the split may get in this mode.
    ///
    /// A list of rows is legible at almost any width — it truncates gracefully and every row still
    /// says what it is. A node canvas is not: squeeze it and the layout has nowhere to spread, so
    /// badges pile up, captions overlap, and the connections the view exists to show stop being
    /// readable. So the graph asks for substantially more room than the list, and the window's own
    /// minimum follows it rather than being fixed at whatever the list needs.
    var minimumBrowserWidth: CGFloat {
        switch self {
        case .list: 420
        case .graph: 760
        }
    }

    /// The window's floor: the browser's minimum plus the inspector's, plus the divider.
    var minimumContentWidth: CGFloat { minimumBrowserWidth + 340 + 12 }

    /// What the split opens at when this mode is switched into. Wide enough for the graph to have
    /// spread itself out before you start dragging anything.
    var idealBrowserWidth: CGFloat {
        switch self {
        case .list: 520
        case .graph: 900
        }
    }
}

/// How the list orders entities.
enum KnowledgeGraphSort: String, CaseIterable {
    /// Most recently updated first — the store's own order, and the one that answers "what did the
    /// agents just learn?".
    case recent
    case name
    /// Most connected first, which surfaces the hubs of the graph.
    case connections

    static let storageKey = "nucleic.knowledgeViewer.sort"

    var label: String {
        switch self {
        case .recent: "Recently updated"
        case .name: "Name"
        case .connections: "Most connected"
        }
    }
}

/// The list's filter and sort, as pure functions over the snapshot so they can be tested without a
/// window.
///
/// Note this filters on **name and type only**, not observation text: the snapshot deliberately
/// carries per-entity counts rather than every observation, so there is no text here to match. The
/// field is labelled "Filter" rather than "Search" for exactly that reason — `nucleic_knowledge_search`
/// is the thing that reads observations.
enum KnowledgeGraphFilter {
    /// The same folding the store's name equality uses (`KnowledgeStore.nameKey`): trim, case-fold,
    /// precompose, so `Café` and `CAFE\u{301}` filter alike. Reimplemented rather than shared
    /// because that one is internal to NucleicCore.
    static func fold(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .precomposedStringWithCanonicalMapping
    }

    static func tokens(_ query: String) -> [String] {
        fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Every token must appear somewhere in the name or the type — the same "all tokens" rule the
    /// store's strongest search tier uses, so a two-word filter narrows instead of widening.
    static func matches(
        _ node: KnowledgeGraphSnapshot.Node, tokens: [String], type: String?
    ) -> Bool {
        if let type, node.type != type { return false }
        guard !tokens.isEmpty else { return true }
        let haystack = fold(node.name) + "\u{1}" + fold(node.type)
        return tokens.allSatisfy { haystack.contains($0) }
    }

    static func apply(
        to nodes: [KnowledgeGraphSnapshot.Node], query: String, type: String?,
        sort: KnowledgeGraphSort
    ) -> [KnowledgeGraphSnapshot.Node] {
        let tokens = tokens(query)
        let filtered = nodes.filter { matches($0, tokens: tokens, type: type) }
        switch sort {
        case .recent:
            return filtered.sorted {
                $0.updatedAt == $1.updatedAt
                    ? fold($0.name) < fold($1.name)
                    : $0.updatedAt > $1.updatedAt
            }
        case .name:
            return filtered.sorted { fold($0.name) < fold($1.name) }
        case .connections:
            return filtered.sorted {
                $0.relationCount == $1.relationCount
                    ? fold($0.name) < fold($1.name)
                    : $0.relationCount > $1.relationCount
            }
        }
    }
}

// MARK: - The window's content

struct KnowledgeGraphViewerView: View {
    let projectID: ProjectID

    @Environment(AppStore.self) private var store
    @State private var model: KnowledgeGraphViewerModel
    @State private var showingNewEntity = false

    @AppStorage(KnowledgeGraphViewMode.storageKey) private var modeRaw = KnowledgeGraphViewMode.list.rawValue
    @AppStorage(KnowledgeGraphSort.storageKey) private var sortRaw = KnowledgeGraphSort.recent.rawValue

    private var mode: KnowledgeGraphViewMode { KnowledgeGraphViewMode(rawValue: modeRaw) ?? .list }
    private var sort: KnowledgeGraphSort { KnowledgeGraphSort(rawValue: sortRaw) ?? .recent }

    init(projectID: ProjectID) {
        self.projectID = projectID
        _model = State(initialValue: KnowledgeGraphViewerModel(projectID: projectID))
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                browser
                    .frame(minWidth: mode.minimumBrowserWidth, idealWidth: mode.idealBrowserWidth)
                    // The two modes are different views to AppKit's splitter, so switching rebuilds
                    // the pane at the new mode's ideal width instead of keeping the divider where
                    // the *other* mode left it — which for graph→list is a needlessly huge list.
                    .id(mode)
                KnowledgeGraphInspector(model: model)
                    .frame(minWidth: 340, idealWidth: 400)
            }
            Divider()
            statusBar
        }
        .background(WindowMinimumWidthSetter(width: mode.minimumContentWidth))
        .sheet(isPresented: $showingNewEntity) {
            KnowledgeGraphNewEntitySheet(model: model)
        }
        .task {
            // Poll rather than observe: the graph lives behind an actor and is written by agents in
            // other processes' sessions, so there is nothing to observe from here. Two seconds is
            // the cadence the Hydrangea viewers use.
            while !Task.isCancelled {
                await model.refresh(using: store)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.secondary)
                TextField("Filter by name or type", text: Binding(
                    get: { model.query }, set: { model.query = $0 }))
                    .textFieldStyle(.plain)
                    .frame(width: 190)
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))

            typeMenu

            Picker("", selection: $modeRaw) {
                ForEach(KnowledgeGraphViewMode.allCases, id: \.rawValue) { mode in
                    Label(mode.label, systemImage: mode.symbol).tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)

            if mode == .list {
                Picker("", selection: $sortRaw) {
                    ForEach(KnowledgeGraphSort.allCases, id: \.rawValue) { sort in
                        Text(sort.label).tag(sort.rawValue)
                    }
                }
                .labelsHidden()
                .frame(width: 160)
            }

            Spacer()

            Text(counts)
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                showingNewEntity = true
            } label: {
                Label("New Entity", systemImage: "plus")
            }
            .help("Add an entity to this project's graph")

            Button {
                Task { await model.refresh(using: store) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh now (the window also reloads every 2 seconds)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var counts: String {
        let snapshot = model.snapshot
        var text = "\(snapshot.totalEntities) entities · \(snapshot.totalRelations) relations · "
            + "\(snapshot.totalObservations) observations"
        if snapshot.isTruncated {
            text += " · showing \(snapshot.nodes.count) most recent"
        }
        return text
    }

    private var typeMenu: some View {
        Menu {
            Button("All types") { model.typeFilter = nil }
            Divider()
            ForEach(model.snapshot.types, id: \.self) { type in
                Button(KnowledgeGraphStyle.typeLabel(type)) { model.typeFilter = type }
            }
        } label: {
            Label(
                model.typeFilter.map(KnowledgeGraphStyle.typeLabel) ?? "All types",
                systemImage: "tag")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: Browser

    @ViewBuilder
    private var browser: some View {
        if let error = model.loadError {
            centered("Couldn't read this project's graph.\n\(error)", symbol: "exclamationmark.triangle")
        } else if !model.isLoaded {
            centered("Loading…", symbol: nil)
        } else if model.snapshot.isEmpty {
            centered(
                "Nothing recorded yet.\nAgents write here with the knowledge tools, or add an entity yourself.",
                symbol: "brain")
        } else if mode == .graph {
            KnowledgeGraphCanvas(model: model) { name in
                Task { await model.select(name, using: store) }
            }
        } else {
            entityList
        }
    }

    private var entityList: some View {
        let nodes = model.filteredNodes(sort: sort)
        return Group {
            if nodes.isEmpty {
                centered("No entity matches this filter.", symbol: "magnifyingglass")
            } else {
                List(nodes, selection: Binding(
                    get: { model.selection },
                    set: { name in Task { await model.select(name, using: store) } }
                )) { node in
                    KnowledgeGraphEntityRow(node: node)
                        .tag(node.name)
                }
                .listStyle(.inset)
            }
        }
    }

    private func centered(_ text: String, symbol: String?) -> some View {
        VStack(spacing: 10) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(.secondary)
            }
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: Status bar

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let status = model.status {
                Image(systemName: status.isError
                    ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(status.isError ? .orange : .green)
                Text(status.message)
                    .font(.caption)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Button {
                    model.clearStatus()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else {
                Text("Edits here are written as \"manual edit\" — they carry no session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.isWriting {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(height: 28)
    }
}

// MARK: - Window minimum

/// Keeps the host window's minimum content width in step with the mode showing inside it, and widens
/// a too-narrow window when the floor rises.
///
/// The width can't be a `.frame(minWidth:)` on the content: that would only tell the hosting
/// controller how small it is willing to be, and a window already narrower than the new floor would
/// stay that way with the split clipped. Switching to the graph in a window sized for the list has
/// to actually move the window's edge, which is an AppKit operation.
private struct WindowMinimumWidthSetter: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> NSView {
        let view = SetterView()
        view.width = width
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? SetterView else { return }
        view.width = width
        view.apply()
    }

    private final class SetterView: NSView {
        var width: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window else { return }
            let screen = window.screen ?? NSScreen.main
            // A content minimum wider than the display would make the whole-window guarantee
            // impossible. On compact displays, let the split view compress to the space that
            // actually exists rather than placing the inspector beyond the right edge.
            let availableContentWidth = screen.map {
                window.contentRect(forFrameRect: $0.visibleFrame).width
            }
            let effectiveWidth = min(width, availableContentWidth ?? width)
            var minimum = window.contentMinSize
            minimum.width = effectiveWidth
            window.contentMinSize = minimum
            let current = window.contentRect(forFrameRect: window.frame).width
            guard current < effectiveWidth else { return }
            var frame = window.frame
            frame.size.width += effectiveWidth - current
            if let visibleFrame = screen?.visibleFrame {
                frame = KnowledgeViewerWindowGeometry.fitting(frame, in: visibleFrame)
            }
            window.setFrame(frame, display: true, animate: false)
        }
    }
}

// MARK: - List row

/// One entity in the list: name, type chip, and the counts that say how much is hanging off it.
private struct KnowledgeGraphEntityRow: View {
    let node: KnowledgeGraphSnapshot.Node

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: KnowledgeGraphStyle.symbol(forType: node.type))
                .foregroundStyle(KnowledgeGraphStyle.color(forType: node.type))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(node.name).fontWeight(.medium).lineLimit(1)
                HStack(spacing: 6) {
                    Text(KnowledgeGraphStyle.typeLabel(node.type))
                        .font(.caption2)
                        .foregroundStyle(KnowledgeGraphStyle.color(forType: node.type))
                    Text("· \(node.observationCount) obs")
                    if node.relationCount > 0 { Text("· \(node.relationCount) rel") }
                    if node.anchorCount > 0 { Text("· \(node.anchorCount) anchor") }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text(node.updatedAt.formatted(.relative(presentation: .numeric)))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }
}

import AppKit
import NucleicCore
import SwiftUI
import UniformTypeIdentifiers

/// Wraps the chat (`SessionDetailView`) in a paneling system: the chat is always
/// centered, with an optional left column, right column, and a row below it. Panels
/// (file explorer, terminal) are dragged from the toolbar palette onto an edge, or
/// added via the Panels menu; the arrangement is the global working layout held by
/// `PanelLayoutStore` and can be saved as a named layout with a default.
///
/// Design: layouts are app-wide rather than per-session so a user settles on one
/// cockpit and every chat opens into it. Each panel is keyed on session + instance
/// id, so switching chats re-roots the file tree / shell at the new worktree while
/// keeping a panel's state stable within a chat.
///
/// A pane can be dragged to any *position*, not just any region: dropping partway down
/// a column inserts it there, and an insertion bar tracks the cursor so the landing
/// place is never a guess. Every rearrangement springs rather than snapping — see
/// `PanelMotion` for why the arrangement animates but a divider drag does not.
struct PaneledChatView: View {
    @Environment(AppStore.self) private var store
    @Environment(PanelLayoutStore.self) private var panels
    @Environment(FileSelectionStore.self) private var fileSelection
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var savingLayout = false
    @State private var layoutNameDraft = ""
    @State private var managingLayouts = false

    /// The in-flight drag, shared with every pane header and drop target below.
    @State private var drag = PanelDragState()
    /// Measured size of each region's stack, so a drop location can be turned into an
    /// insertion index (and the insertion bar placed at it) without per-pane geometry.
    @State private var stackSizes: [PanelSlot: CGSize] = [:]

    /// Thickness of an empty region's drop rail, and of a resize handle.
    private let railThickness: CGFloat = 12
    private let handleThickness: CGFloat = 7
    /// Thickness of the insertion bar drawn at the pending drop position.
    private let insertionBarThickness: CGFloat = 3

    private var session: Session? { store.openSession }
    private var layout: PanelLayout { panels.working }

    /// The worktree's folder name — used as the subtitle for the Files and Terminal
    /// headers (both are rooted there), echoing the chat header's status line so the
    /// pane headers are the same height.
    private var worktreeName: String {
        guard let path = session?.worktreePath else { return "No worktree" }
        return (path as NSString).lastPathComponent
    }

    /// Per-kind subtitle shown under the title in each pane's chat-matching header.
    private func subtitle(for kind: PanelKind) -> String {
        switch kind {
        case .fileExplorer, .terminal, .vmMonitor:
            worktreeName
        case .editor:
            fileSelection.selected.map { ($0.path as NSString).lastPathComponent } ?? "No file open"
        case .subagents:
            subagentsSubtitle
        case .nashViewer:
            nashViewerSubtitle
        }
    }

    /// The Nash Viewer header's status line: how many shell emissions this chat has produced since
    /// launch (the lifetime total, not the retained ring — it keeps counting past the trim), plus
    /// how many bytes nash intercepted crossing pipes, redirects, and `$(…)`. That byte figure is
    /// the panel's whole claim — data nothing else in the app can see — so it belongs in the header
    /// rather than costing a row of the narrow panel to display.
    private var nashViewerSubtitle: String {
        guard let id = session?.id else { return "No chat open" }
        let count = store.nashEvents.total(for: id)
        let emissions = switch count {
        case 0: "No emissions"
        case 1: "1 emission"
        default: "\(count) emissions"
        }
        // Retained rows only: the lifetime totals count events, not their sizes, and re-deriving
        // bytes past the ring trim would need payloads that were deliberately dropped.
        let bytes = store.nashEvents.events(for: id)
            .filter(\.kind.carriesPayload)
            .reduce(0) { $0 + ($1.bytes ?? 0) }
        guard bytes > 0 else { return emissions }
        return "\(emissions) · \(NashEventLog.formatBytes(bytes)) intercepted"
    }

    /// The Subagents header's status line: a live count of the workers this chat has spawned.
    private var subagentsSubtitle: String {
        guard let id = session?.id else { return "No chat open" }
        let count = store.subagentSummaries(for: id).count
        switch count {
        case 0: return "No subagents"
        case 1: return "1 subagent"
        default: return "\(count) subagents"
        }
    }

    /// Pane-specific header controls: the editor surfaces its Save/Preview icons in
    /// the header; other panes have none.
    private func headerAccessory(for kind: PanelKind) -> AnyView {
        switch kind {
        case .editor: AnyView(EditorHeaderControls())
        case .fileExplorer, .terminal, .vmMonitor, .subagents, .nashViewer: AnyView(EmptyView())
        }
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                leftRegion(container: geo.size)
                centerStack(container: geo.size)
                rightRegion(container: geo.size)
            }
            // Keyed on the arrangement alone, so adding, closing, reordering and
            // re-slotting a pane all spring — while a divider drag, which changes only
            // the region sizes, keeps tracking the cursor frame-for-frame.
            .animation(PanelMotion.layout(reduceMotion), value: layout.arrangement)
        }
        .environment(drag)
        .toolbar { ToolbarItem { panelsMenu } }
        // A file path is worktree-relative to the open chat; clear the shared
        // selection when the chat changes so the Editor never shows another
        // worktree's file.
        .onChange(of: session?.id) { _, _ in fileSelection.clear() }
        .alert("Save Layout", isPresented: $savingLayout) {
            TextField("Layout name", text: $layoutNameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") { panels.saveWorking(as: layoutNameDraft) }
        } message: {
            Text("Saves the current panel arrangement. Reusing a name overwrites that layout.")
        }
        .sheet(isPresented: $managingLayouts) { ManageLayoutsSheet() }
    }

    // MARK: - Regions

    @ViewBuilder
    private func leftRegion(container: CGSize) -> some View {
        if layout.left.isEmpty {
            edgeRail(.left)
                .transition(.opacity)
        } else {
            panelStack(.left, axis: .vertical)
                .frame(width: clampWidth(layout.leftWidth, container: container))
                .transition(PanelMotion.region(.left, reduceMotion))
            ResizeHandle(axis: .horizontal, sign: 1, value: layout.leftWidth,
                         range: widthRange(container),
                         onChange: { panels.setWidth($0, for: .left) },
                         onCommit: { panels.commitSizes() })
                .frame(width: handleThickness)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func rightRegion(container: CGSize) -> some View {
        if layout.right.isEmpty {
            edgeRail(.right)
                .transition(.opacity)
        } else {
            ResizeHandle(axis: .horizontal, sign: -1, value: layout.rightWidth,
                         range: widthRange(container),
                         onChange: { panels.setWidth($0, for: .right) },
                         onCommit: { panels.commitSizes() })
                .frame(width: handleThickness)
                .transition(.opacity)
            panelStack(.right, axis: .vertical)
                .frame(width: clampWidth(layout.rightWidth, container: container))
                .transition(PanelMotion.region(.right, reduceMotion))
        }
    }

    @ViewBuilder
    private func centerStack(container: CGSize) -> some View {
        VStack(spacing: 0) {
            SessionDetailView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if layout.bottom.isEmpty {
                edgeRail(.bottom)
                    .transition(.opacity)
            } else {
                ResizeHandle(axis: .vertical, sign: -1, value: layout.bottomHeight,
                             range: heightRange(container),
                             onChange: { panels.setBottomHeight($0) },
                             onCommit: { panels.commitSizes() })
                    .frame(height: handleThickness)
                    .transition(.opacity)
                panelStack(.bottom, axis: .horizontal)
                    .frame(height: clampHeight(layout.bottomHeight, container: container))
                    .transition(PanelMotion.region(.bottom, reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The panels in a slot, stacked flush along `axis` and separated by hairline
    /// dividers (no insets/cards). The whole region is a *positional* drop target: where
    /// along the stack the pointer sits decides which index a dropped pane lands at, and
    /// the insertion bar shows that choice while the drag is still in the air.
    @ViewBuilder
    private func panelStack(_ slot: PanelSlot, axis: Axis) -> some View {
        let items = layout.instances(in: slot)
        Group {
            if axis == .vertical {
                VStack(spacing: 0) { panelViews(items) }
            } else {
                HStack(spacing: 0) { panelViews(items) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DetailSurface(layer: .inner))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { stackSizes[slot] = $0 }
        .overlay { insertionBar(slot, axis: axis, count: items.count) }
        .onDrop(
            of: [.nucleicPanel],
            delegate: PanelStackDrop(
                slot: slot, axis: axis, count: items.count,
                extent: extent(stackSizes[slot] ?? .zero, along: axis),
                state: drag,
                apply: { payload, index in panels.drop(payload, into: slot, at: index) }))
    }

    @ViewBuilder
    private func panelViews(_ items: [PanelInstance]) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { index, instance in
            if index > 0 { Divider() }
            PanelContainer(
                instance: instance, session: session,
                headerStyle: .prominent,
                headerSubtitle: subtitle(for: instance.kind),
                headerAccessory: headerAccessory(for: instance.kind)
            ) {
                panels.remove(instance.id)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(PanelMotion.pane(reduceMotion))
        }
    }

    // MARK: - Drop feedback

    /// The bar marking where a dropped pane will land, plus a wash over the region that
    /// will receive it.
    ///
    /// Always mounted, and merely transparent when this region isn't the target, so
    /// sliding the cursor from one insertion point to the next *moves* the bar instead
    /// of blinking a second one into existence somewhere else.
    private func insertionBar(_ slot: PanelSlot, axis: Axis, count: Int) -> some View {
        let active = drag.target?.slot == slot
        let span = extent(stackSizes[slot] ?? .zero, along: axis)
        // Panes in a stack all carry `maxWidth/maxHeight: .infinity`, so the region is
        // divided into `count` equal parts and index N's boundary is simply N parts down.
        let unit = count > 0 ? span / CGFloat(count) : 0
        let offset = (CGFloat(drag.target?.index ?? 0) * unit)
            .clamped(to: 0 ... max(0, span - insertionBarThickness))
        return ZStack(alignment: axis == .vertical ? .top : .leading) {
            palette.accent.opacity(0.10)
            Capsule()
                .fill(palette.accent)
                .frame(width: axis == .vertical ? nil : insertionBarThickness,
                       height: axis == .vertical ? insertionBarThickness : nil)
                .padding(axis == .vertical ? .horizontal : .vertical, 5)
                .shadow(color: palette.accent.opacity(0.5), radius: 5)
                .offset(x: axis == .vertical ? 0 : offset,
                        y: axis == .vertical ? offset : 0)
        }
        .opacity(active ? 1 : 0)
        .allowsHitTesting(false)
        .animation(PanelMotion.indicator(reduceMotion), value: drag.target)
    }

    private func extent(_ size: CGSize, along axis: Axis) -> CGFloat {
        axis == .vertical ? size.height : size.width
    }

    /// A thin strip along an empty region's edge: a drop target that highlights when
    /// a panel is dragged over it. Clicking it offers the same add menu as the
    /// toolbar, so panels are reachable without a drag too.
    private func edgeRail(_ slot: PanelSlot) -> some View {
        EdgeRail(slot: slot, thickness: railThickness,
                 onAdd: { panels.add($0, to: slot) },
                 onDrop: { panels.drop($0, into: slot) })
    }

    // MARK: - Sizing

    private func widthRange(_ container: CGSize) -> ClosedRange<CGFloat> {
        160 ... max(200, container.width * 0.5)
    }
    private func heightRange(_ container: CGSize) -> ClosedRange<CGFloat> {
        120 ... max(160, container.height * 0.6)
    }
    private func clampWidth(_ value: CGFloat, container: CGSize) -> CGFloat {
        value.clamped(to: widthRange(container))
    }
    private func clampHeight(_ value: CGFloat, container: CGSize) -> CGFloat {
        value.clamped(to: heightRange(container))
    }

    // MARK: - Toolbar

    private var panelsMenu: some View {
        Menu {
            Section("Add panel") {
                ForEach(PanelKind.allCases) { kind in
                    Menu {
                        ForEach(PanelSlot.allCases, id: \.self) { slot in
                            Button { panels.add(kind, to: slot) } label: {
                                Label(slot.label, systemImage: slot.systemImage)
                            }
                        }
                    } label: {
                        Label(kind.title, systemImage: kind.systemImage)
                    }
                }
            }
            if !panels.saved.isEmpty {
                Section("Layouts") {
                    ForEach(panels.saved) { saved in
                        Button { panels.apply(saved) } label: {
                            layoutMenuLabel(saved)
                        }
                    }
                }
            }
            Section {
                Button("Save Current Layout…", systemImage: "square.and.arrow.down") {
                    layoutNameDraft = ""
                    savingLayout = true
                }
                Button("Manage Layouts…", systemImage: "slider.horizontal.3") {
                    managingLayouts = true
                }
                if !layout.left.isEmpty || !layout.right.isEmpty || !layout.bottom.isEmpty {
                    Button("Clear Panels", systemImage: "xmark.rectangle", role: .destructive) {
                        panels.clearAll()
                    }
                }
            }
        } label: {
            Label("Panels", systemImage: "rectangle.split.3x1")
        }
        .tint(.white)
        .help("Add panels around the chat, or apply a saved layout")
    }

    @ViewBuilder
    private func layoutMenuLabel(_ saved: PanelLayout) -> some View {
        let isDefault = panels.defaultLayoutID == saved.id
        let isActive = panels.matchesWorking(saved)
        if isActive {
            Label(saved.name, systemImage: "checkmark")
        } else if isDefault {
            Label("\(saved.name)  (default)", systemImage: "house")
        } else {
            Text(saved.name)
        }
    }
}

// MARK: - Positional drop

/// Turns a pointer position inside a region's stack into an insertion index, publishes
/// it so the bar can follow the cursor, and applies it on release.
///
/// This is a full `DropDelegate` rather than the simpler `dropDestination` the region
/// used to carry because only a delegate is told where the pointer is *during* the
/// drag. `dropDestination` reports a plain "targeted" flag and the location only at the
/// moment of the drop — enough to place a pane, but not enough to show the user where
/// it is going before they commit.
private struct PanelStackDrop: DropDelegate {
    let slot: PanelSlot
    let axis: Axis
    let count: Int
    let extent: CGFloat
    let state: PanelDragState
    let apply: (PanelDrag, Int) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.nucleicPanel])
    }

    func dropEntered(info: DropInfo) {
        state.target = PanelDropTarget(slot: slot, index: index(at: info.location))
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        state.target = PanelDropTarget(slot: slot, index: index(at: info.location))
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        // Only clear a target this region owns: the neighbouring region's `dropEntered`
        // may already have claimed it, and order between the two isn't guaranteed.
        if state.target?.slot == slot { state.target = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        // The payload is known synchronously — the pane header recorded it as the drag
        // began — so there is no async item-provider load between release and landing,
        // and the arrangement changes in the same frame the mouse comes up.
        guard let payload = state.dragging else { return false }
        let target = index(at: info.location)
        state.end()
        apply(payload, target)
        return true
    }

    /// The index a pane released at `location` should take. Boundaries sit at pane
    /// midpoints — the usual "insert before or after whichever pane you're over" rule —
    /// which is why the halves round outward to 0 and `count`.
    private func index(at location: CGPoint) -> Int {
        guard count > 0, extent > 0 else { return 0 }
        let position = axis == .vertical ? location.y : location.x
        let raw = (position / extent) * CGFloat(count)
        return Int((raw + 0.5).rounded(.down)).clamped(to: 0 ... count)
    }
}

// MARK: - Edge rail

/// The slim strip shown along an empty region: it looks like an ordinary split
/// divider (a hairline against the chat) until you hover or drag a panel over it,
/// when it reveals a short line (vertical on the side columns, horizontal on the
/// bottom row) and tints — so the chat reads as flush to the window edge
/// rather than boxed in by gutters. Clicking offers the same add menu as the
/// toolbar; it's also a drop target.
private struct EdgeRail: View {
    let slot: PanelSlot
    let thickness: CGFloat
    let onAdd: (PanelKind) -> Void
    let onDrop: (PanelDrag) -> Void

    @State private var targeted = false
    @State private var hovering = false
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PanelDragState.self) private var drag

    private var isVerticalStrip: Bool { slot != .bottom }
    private var active: Bool { targeted || hovering }
    /// A drag is in flight somewhere in the window. Every empty rail leans out and
    /// brightens a little, so the regions a pane *could* go to are visible before the
    /// cursor reaches one — otherwise an empty region is a 12pt hairline the user has to
    /// already know about.
    private var armed: Bool { drag.dragging != nil }

    /// The rail widens as it becomes relevant: a hairline at rest, a little proud while
    /// a drag is live, and a clear gutter once the cursor is actually over it.
    private var width: CGFloat {
        if targeted { thickness + 10 } else if armed { thickness + 4 } else { thickness }
    }

    /// The edge of the strip that faces the chat, where the hairline divider sits.
    private var hairlineAlignment: Alignment {
        switch slot {
        case .left: .trailing
        case .right: .leading
        case .bottom: .top
        }
    }

    var body: some View {
        Menu {
            ForEach(PanelKind.allCases) { kind in
                Button { onAdd(kind) } label: { Label(kind.title, systemImage: kind.systemImage) }
            }
        } label: {
            ZStack {
                (targeted ? palette.accent.opacity(0.25) : Color.clear)
                Capsule()
                    .fill(active ? palette.accent : Color.secondary)
                    .frame(width: isVerticalStrip ? 2 : (active ? 30 : 18),
                           height: isVerticalStrip ? (active ? 30 : 18) : 2)
                    .opacity(active ? 1 : (armed ? 0.7 : 0.35))
            }
            .overlay(alignment: hairlineAlignment) {
                Rectangle().fill(AppTheme.hairline)
                    .frame(width: isVerticalStrip ? 1 : nil, height: isVerticalStrip ? nil : 1)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: isVerticalStrip ? width : nil,
               height: isVerticalStrip ? nil : width)
        .onHover { hovering = $0 }
        .help("Drop a panel here, or click to add one")
        .dropDestination(for: PanelDrag.self) { drags, _ in
            guard let payload = drags.first ?? drag.dragging else { return false }
            drag.end()
            onDrop(payload)
            return true
        } isTargeted: { targeted = $0 }
        .animation(PanelMotion.lift(reduceMotion), value: [active, armed])
    }
}

// MARK: - Resize handle

/// A draggable divider that adjusts a region's width or height. `sign` flips the
/// drag direction so the same control works whether the region is leading
/// (handle trails it) or trailing (handle leads it).
///
/// The gesture is measured in *global* coordinates on purpose: the handle moves as
/// the region resizes, so a local-space `translation` would be measured against a
/// frame that's shifting under it — a feedback loop that makes the drag jitter. A
/// global translation is independent of the handle's own movement, so the drag
/// tracks the cursor smoothly.
private struct ResizeHandle: View {
    enum Axis { case horizontal, vertical }
    let axis: Axis
    let sign: CGFloat
    let value: CGFloat
    let range: ClosedRange<CGFloat>
    let onChange: (CGFloat) -> Void
    let onCommit: () -> Void

    @State private var base: CGFloat?
    @State private var hovering = false
    @State private var dragging = false
    @Environment(\.appPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The divider thickens and picks up the accent while it's in play, so it reads as a
    /// control rather than as the hairline it otherwise pretends to be.
    private var engaged: Bool { hovering || dragging }

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .overlay(
                Rectangle().fill(engaged ? palette.accent : AppTheme.hairline)
                    .frame(width: axis == .horizontal ? (engaged ? 3 : 1) : nil,
                           height: axis == .vertical ? (engaged ? 3 : 1) : nil))
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if inside {
                    (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
                } else {
                    NSCursor.arrow.set()
                }
            }
            // Keyed on `engaged` only: the divider's own position must never animate, or
            // it would lag the cursor it is being dragged by.
            .animation(PanelMotion.hover(reduceMotion), value: engaged)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { g in
                        let start = base ?? value
                        if base == nil { base = value }
                        dragging = true
                        let raw = axis == .horizontal ? g.translation.width : g.translation.height
                        onChange((start + sign * raw).clamped(to: range))
                    }
                    .onEnded { _ in base = nil; dragging = false; onCommit() }
            )
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

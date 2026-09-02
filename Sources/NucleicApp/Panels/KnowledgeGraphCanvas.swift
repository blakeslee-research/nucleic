import SwiftUI
import AppKit
import NucleicCore

/// The Knowledge Graph viewer's **graph** reading: one badge per entity, one arrow per relation,
/// laid out by a live `KnowledgeGraphSimulation` the reader can push around.
///
/// The list answers "what does the graph hold"; this answers "what is connected to what" — which is
/// the question the relations exist to record and the one a list of rows cannot show. The layout is
/// magnetic rather than fixed: nodes shove each other apart, relations pull their ends back to a
/// readable distance, and the whole picture cools to a stop a few seconds after anything disturbs
/// it. Motion is the point — watching a cluster pull itself together says more about the graph's
/// shape than any single frame of it does — but a canvas that never came to rest would be
/// unreadable, so the simulation is on a cooling schedule and this view stops redrawing entirely
/// once it settles.
///
/// Names are drawn under the badges, but only while there is room for them: past a few dozen
/// entities ``KnowledgeGraphLabels`` hands captions out to the most connected node in each patch of
/// canvas, so a large graph reads as a labelled map rather than a pile of overlapping text. Zooming
/// in spreads the nodes out and more names appear.
///
/// Everything is drawn into one `Canvas` rather than as a `ForEach` of node views: at sixty frames a
/// second with the snapshot's 500-entity cap, laying out that many real SwiftUI views per frame is
/// the entire budget. The cost of that choice is hit-testing and tooltips, which this does itself.
struct KnowledgeGraphCanvas: View {
    let model: KnowledgeGraphViewerModel
    /// Called with the tapped entity, or nil when the tap cleared the selection.
    let onSelect: (String?) -> Void

    /// Base node circle diameter, before the observation-count bump.
    private static let nodeDiameter: CGFloat = 34
    /// Floor on a badge, whatever the layout's spacing works out to. A graph big enough to push
    /// against this is one the reader has to zoom into anyway, and a node drawn smaller than this
    /// stops reading as a node at all — better a row of dots that overlap slightly at the fitted
    /// zoom than a scatter of specks.
    private static let minimumBadgeDiameter: CGFloat = 9
    /// How wide a caption may get before it wraps onto another line.
    static let captionWidth: CGFloat = 104
    private static let zoomRange: ClosedRange<CGFloat> = 0.25...6

    @State private var sim = KnowledgeGraphSimulation()
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    /// Once the reader has zoomed or panned, the canvas stops reframing itself — being yanked back
    /// to "fit" while you are reading one corner is the most irritating thing a graph view does.
    @State private var isManuallyFramed = false
    /// The live auto-framing, eased toward its target so a settling layout reads as a slow camera
    /// pull-back rather than a shimmer.
    @State private var framing = GraphFraming()
    @State private var hovered: String?
    @State private var gesture: GestureState?
    @State private var magnifyOrigin: CGFloat?
    @State private var lastTick: Date?
    /// The snapshot's nodes by name. Drawing edges and hit-testing both need a node's badge size,
    /// and a linear search per edge would make the draw quadratic in a graph this view is otherwise
    /// happy to handle.
    @State private var nodesByName: [String: KnowledgeGraphSnapshot.Node] = [:]

    /// 60 Hz. The handler returns immediately while the layout is at rest, so an idle canvas costs a
    /// timer callback and no redraw at all.
    private let ticker = Timer.publish(every: 1.0 / 60, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let layout = GraphCanvasLayout(
                    size: geo.size, framing: framing, zoom: zoom, pan: pan)
                ZStack(alignment: .topTrailing) {
                    Canvas(rendersAsynchronously: false) { context, size in
                        draw(in: context, layout: GraphCanvasLayout(
                            size: size, framing: framing, zoom: zoom, pan: pan))
                    }
                    .contentShape(Rectangle())
                    .gesture(pointerGesture(layout: layout))
                    .simultaneousGesture(magnifyGesture)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): hovered = node(at: point, layout: layout)
                        case .ended: hovered = nil
                        }
                    }
                    .background(ScrollWheelReader { event, point in
                        handleScroll(event, at: point, layout: layout)
                    })
                    controls
                        .padding(10)
                    if let hovered, let node = nodesByName[hovered] {
                        tooltip(for: node)
                    }
                }
                .onChange(of: geo.size) { _, _ in
                    if !isManuallyFramed { reframe(animated: false) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            KnowledgeGraphLegend(snapshot: model.snapshot)
        }
        .padding(12)
        .onAppear { adopt() }
        // The model assigns `positions` (the deterministic seed, computed off the main actor) one
        // `await` after `snapshot`, so both are watched: whichever lands second completes the sync.
        .onChange(of: model.snapshot) { _, _ in adopt() }
        .onChange(of: model.positions) { _, _ in adopt() }
        .onReceive(ticker) { now in tick(at: now) }
    }

    // MARK: - Simulation driving

    /// Hand the current snapshot to the simulation, seeded by the model's one-shot layout.
    ///
    /// Deferred until the seed covers the snapshot, because those two land one `await` apart: a sync
    /// run against a half-stale seed would drop a brand-new entity on the rim instead of where the
    /// deterministic layout wanted it. The seed always catches up, so this is a wait, not a skip.
    private func adopt() {
        let snapshot = model.snapshot
        let seed = model.positions
        guard seed.count >= snapshot.nodes.count else { return }
        nodesByName = Dictionary(
            snapshot.nodes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        sim.sync(with: snapshot, seed: seed)
        if !isManuallyFramed { reframe(animated: !sim.isEmpty) }
    }

    /// One frame. `deltaTime` comes from the wall clock rather than the nominal 1/60 so a stalled
    /// run loop doesn't leave the layout running in slow motion; the simulation clamps it.
    private func tick(at now: Date) {
        let previous = lastTick
        lastTick = now
        guard !sim.isSettled else { return }
        sim.step(previous.map { now.timeIntervalSince($0) } ?? 1.0 / 60)
        if !isManuallyFramed { reframe(animated: true) }
    }

    /// Recompute the auto-framing from where the nodes actually are — eased while the layout is
    /// moving, snapped when the window resized or the graph was replaced wholesale.
    private func reframe(animated: Bool) {
        let target = GraphFraming.fitting(sim.positions.values)
        framing = animated ? framing.eased(toward: target) : target
    }

    // MARK: - Interaction

    /// One gesture from pointer-down to pointer-up, because what a press means depends on what is
    /// under it: a node is dragged (and parked where it lands), empty canvas pans, and a press that
    /// never moved is a click on whatever it was over.
    private func pointerGesture(layout: GraphCanvasLayout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if gesture == nil {
                    gesture = GestureState(
                        node: node(at: value.startLocation, layout: layout), panOrigin: pan)
                }
                guard let gesture else { return }
                if let name = gesture.node {
                    sim.pin(name, at: layout.unitPoint(value.location))
                } else {
                    pan = CGSize(
                        width: gesture.panOrigin.width + value.translation.width,
                        height: gesture.panOrigin.height + value.translation.height)
                    isManuallyFramed = true
                }
            }
            .onEnded { value in
                let press = gesture
                gesture = nil
                // A press that moved is a drag or a pan; only a still one is a click.
                let moved = abs(value.translation.width) + abs(value.translation.height)
                guard moved < 4 else { return }
                if let name = press?.node ?? node(at: value.location, layout: layout) {
                    onSelect(model.selection == name ? nil : name)
                } else {
                    onSelect(nil)
                }
            }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                // `magnification` is cumulative over the gesture, so it applies to the zoom the
                // pinch started from rather than compounding on every callback.
                let base = magnifyOrigin ?? zoom
                if magnifyOrigin == nil { magnifyOrigin = base }
                applyZoom(to: base * value.magnification, at: nil, layout: nil)
            }
            .onEnded { _ in magnifyOrigin = nil }
    }

    /// Trackpad scrolling pans; a mouse wheel — or any scroll with ⌘/⌥ held — zooms. The two are
    /// told apart by `hasPreciseScrollingDeltas`, which is exactly the "this came from a trackpad"
    /// bit, so each input device does what its users expect of it.
    private func handleScroll(
        _ event: NSEvent, at point: CGPoint, layout: GraphCanvasLayout
    ) -> Bool {
        let wantsZoom = !event.hasPreciseScrollingDeltas
            || event.modifierFlags.contains(.command)
            || event.modifierFlags.contains(.option)
        if wantsZoom {
            guard event.scrollingDeltaY != 0 else { return false }
            let rate = event.hasPreciseScrollingDeltas ? 0.006 : 0.06
            applyZoom(
                to: zoom * CGFloat(exp(event.scrollingDeltaY * rate)), at: point, layout: layout)
        } else {
            guard event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return false }
            pan.width += event.scrollingDeltaX
            pan.height += event.scrollingDeltaY
            isManuallyFramed = true
        }
        return true
    }

    /// Zoom, keeping whatever sits under `anchor` under it. Without that, zooming walks the thing
    /// you were reading off the edge of the canvas.
    private func applyZoom(to requested: CGFloat, at anchor: CGPoint?, layout: GraphCanvasLayout?) {
        let clamped = min(max(requested, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        guard clamped != zoom else { return }
        if let anchor, let layout {
            let unit = layout.unitPoint(anchor)
            let after = GraphCanvasLayout(
                size: layout.size, framing: framing, zoom: clamped, pan: pan)
            let moved = after.screenPoint(unit)
            pan.width += anchor.x - moved.x
            pan.height += anchor.y - moved.y
        }
        zoom = clamped
        isManuallyFramed = true
    }

    /// The entity under a point, or nil. Picks the *nearest* badge containing the point, so clicking
    /// where two overlap selects the one you were aiming at rather than whichever drew on top.
    private func node(at point: CGPoint, layout: GraphCanvasLayout) -> String? {
        var best: (name: String, distance: CGFloat)?
        for (name, position) in sim.positions {
            guard let node = nodesByName[name] else { continue }
            let center = layout.screenPoint(position)
            let dx = point.x - center.x, dy = point.y - center.y
            let distance = (dx * dx + dy * dy).squareRoot()
            // A generous floor on the target, so a badge the layout has shrunk to a dot in a big
            // graph is still something a pointer can land on.
            let target = max(11, badgeDiameter(node, scale: layout.pointsPerUnit) / 2 + 3)
            guard distance <= target else { continue }
            if best == nil || distance < best!.distance { best = (name, distance) }
        }
        return best?.name
    }

    private func fitToGraph() {
        zoom = 1
        pan = .zero
        isManuallyFramed = false
        reframe(animated: false)
    }

    private func resetLayout() {
        sim.reset(to: model.snapshot, seed: model.positions)
        fitToGraph()
    }

    // MARK: - Overlays

    private var controls: some View {
        HStack(spacing: 8) {
            if !sim.pinnedNames.isEmpty {
                Button {
                    sim.unpinAll()
                } label: {
                    Label("Release \(sim.pinnedNames.count)", systemImage: "pin.slash")
                }
                .help("Hand the nodes you dragged back to the layout")
                Divider().frame(height: 12)
            }
            Button { applyZoom(to: zoom / 1.3, at: nil, layout: nil) } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("Zoom out")
            .disabled(zoom <= Self.zoomRange.lowerBound)
            Button { applyZoom(to: zoom * 1.3, at: nil, layout: nil) } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("Zoom in")
            .disabled(zoom >= Self.zoomRange.upperBound)
            Button(action: fitToGraph) {
                Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
            }
            .help("Fit the whole graph")
            Button(action: resetLayout) {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            .help("Lay the graph out again from scratch")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.18)))
    }

    /// What a SwiftUI node view would have said in its `.help`. Drawing into a `Canvas` gives up
    /// per-node tooltips, and the counts are half the reason to hover a node in the first place.
    private func tooltip(for node: KnowledgeGraphSnapshot.Node) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(node.name).font(.caption).fontWeight(.medium)
            Text("\(KnowledgeGraphStyle.typeLabel(node.type)) · \(node.observationCount) obs · "
                + "\(node.relationCount) rel"
                + (node.anchorCount > 0 ? " · \(node.anchorCount) anchor" : ""))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.18)))
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .allowsHitTesting(false)
    }

    // MARK: - Drawing

    private func draw(in context: GraphicsContext, layout: GraphCanvasLayout) {
        let points = sim.positions
        for edge in model.snapshot.edges {
            draw(edge, in: context, layout: layout, points: points)
        }

        let captioned = captionedNames(in: layout, points: points)
        // Selection and hover last, so the node you are looking at is never buried under a neighbor.
        for node in model.snapshot.nodes.sorted(by: { emphasis($0.name) < emphasis($1.name) }) {
            guard let position = points[node.name] else { continue }
            draw(
                node, at: layout.screenPoint(position), in: context,
                scale: layout.pointsPerUnit,
                showsCaption: captioned?.contains(node.name) ?? true)
        }
    }

    /// Which entities get a caption this frame, or nil when the graph is small enough that they all
    /// do. Recomputed per frame rather than cached, because the answer is about where the nodes are
    /// *on screen*: it has to change when the layout moves and when the reader zooms or pans.
    private func captionedNames(
        in layout: GraphCanvasLayout, points: [String: KnowledgeGraphPoint]
    ) -> Set<String>? {
        let nodes = model.snapshot.nodes
        guard nodes.count > KnowledgeGraphLabels.declutterAbove else { return nil }
        let candidates = nodes.compactMap { node in
            points[node.name].map {
                KnowledgeGraphLabels.Candidate(
                    name: node.name, center: layout.screenPoint($0),
                    relationCount: node.relationCount, observationCount: node.observationCount,
                    isForced: emphasis(node.name) >= 2)
            }
        }
        return KnowledgeGraphLabels.visible(
            candidates, in: CGRect(origin: .zero, size: layout.size))
    }

    /// Draw-order rank: 0 ordinary, 1 pinned, 2 hovered, 3 selected.
    private func emphasis(_ name: String) -> Int {
        if model.selection == name { return 3 }
        if hovered == name { return 2 }
        if sim.isPinned(name) { return 1 }
        return 0
    }

    /// One entity: its type's glyph in a ring sized by how much is recorded about it, and its name
    /// underneath. Entities the filter excludes stay drawn but dimmed, so filtering narrows
    /// attention without moving anything.
    private func draw(
        _ node: KnowledgeGraphSnapshot.Node, at center: CGPoint, in context: GraphicsContext,
        scale: CGFloat, showsCaption: Bool
    ) {
        let selected = model.selection == node.name
        let isHovered = hovered == node.name
        let tint = KnowledgeGraphStyle.color(forType: node.type)
        let alpha: Double = model.matchesFilter(node) ? 1 : 0.22
        let diameter = badgeDiameter(node, scale: scale)
        let circle = CGRect(
            x: center.x - diameter / 2, y: center.y - diameter / 2,
            width: diameter, height: diameter)

        context.fill(Path(ellipseIn: circle), with: .color(tint.opacity(0.16 * alpha)))
        context.stroke(
            Path(ellipseIn: circle.insetBy(dx: 0.5, dy: 0.5)),
            with: .color(
                selected
                    ? Color.accentColor.opacity(alpha)
                    : tint.opacity((isHovered ? 1 : 0.7) * alpha)),
            lineWidth: selected ? 2.5 : (isHovered ? 1.8 : 1))

        // The glyph rides the badge down, and stops being drawn once it is too small to be a glyph
        // rather than a smudge — at which point the badge's fill and tint still say what type it is.
        if diameter >= 15 {
            context.draw(
                context.resolve(
                    Text(Image(systemName: KnowledgeGraphStyle.symbol(forType: node.type)))
                        .font(.system(size: min(13, diameter * 0.42)))
                        .foregroundStyle(Color.primary.opacity(alpha))),
                at: center, anchor: .center)
        }

        // The corner marks need a corner to sit in. On a badge shrunk to a dot there isn't one, and
        // crowding them in would leave a smear that reads as neither mark nor node.
        let marks = diameter >= 26
        let markInset = diameter * 0.12 + 1
        if node.anchorCount > 0, marks {
            // An anchored entity points at files — worth marking, since anchors are where a reader
            // is told to start reading code.
            context.draw(
                context.resolve(
                    Text(Image(systemName: "paperclip"))
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.secondary.opacity(alpha))),
                at: CGPoint(x: center.x + diameter / 2 - markInset, y: center.y - diameter / 2 + markInset),
                anchor: .center)
        }
        if sim.isPinned(node.name), marks {
            // Parked by hand: it stays put until released, and saying so is the only way a reader
            // can tell a node they dragged from one the layout happened to settle there.
            context.draw(
                context.resolve(
                    Text(Image(systemName: "pin.fill"))
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.accentColor.opacity(alpha))),
                at: CGPoint(x: center.x - diameter / 2 + markInset, y: center.y - diameter / 2 + markInset),
                anchor: .center)
        }

        guard showsCaption else { return }
        // Wrapped, never middle-elided: an entity's name is the one thing on this canvas that has to
        // be readable, and `Knowl…iewer` identifies nothing.
        let caption = context.resolve(
            Text(KnowledgeGraphStyle.wrappable(node.name))
                .font(.caption2)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(Color.primary.opacity(alpha)))
        let measured = caption.measure(in: CGSize(width: Self.captionWidth, height: 60))
        let box = CGRect(
            x: center.x - measured.width / 2, y: center.y + diameter / 2 + 4,
            width: measured.width, height: measured.height)
        // A plate behind the text, so two captions that overlap in a dense graph stay legible
        // instead of interleaving into mush.
        context.fill(
            Path(roundedRect: box.insetBy(dx: -3, dy: -1), cornerRadius: 3),
            with: .color(KnowledgeGraphStyle.labelBackground.opacity(alpha)))
        context.draw(caption, in: box)
    }

    /// Grows with the observation count, flattened by a square root so a 40-fact entity is bigger
    /// than a 4-fact one without being ten times the size — but never wider than the room the layout
    /// set aside for it.
    ///
    /// That cap is what makes "no two nodes overlap" a promise about the picture rather than about
    /// the physics. The layout keeps every pair of nodes at least their two radii apart, in its own
    /// unit space; `scale` converts one of those radii into points, and a badge drawn inside it
    /// cannot reach its neighbor whatever the graph looks like or how far the reader has zoomed out.
    /// Without it the two disagree, and they disagree worst exactly where it matters: a big graph is
    /// fitted into the window at a small scale, so the room per node shrinks while a badge drawn at
    /// its natural size does not.
    ///
    /// A shade under the full radius, since a badge that exactly fills its room leaves its ring
    /// touching the neighbor's, and the arrowhead of a relation needs somewhere to land.
    private func badgeDiameter(_ node: KnowledgeGraphSnapshot.Node, scale: CGFloat) -> CGFloat {
        let natural = Self.nodeDiameter + min(16, CGFloat(Double(node.observationCount).squareRoot() * 3.2))
        guard let unit = sim.radius(of: node.name) else { return natural }
        return max(Self.minimumBadgeDiameter, min(natural, CGFloat(unit) * scale * 2 * 0.94))
    }

    private func radius(of name: String, scale: CGFloat) -> CGFloat {
        guard let node = nodesByName[name] else { return Self.nodeDiameter / 2 }
        return badgeDiameter(node, scale: scale) / 2
    }

    /// One relation: a line from tail to head, an arrowhead so direction reads (relations are
    /// directed — "A serializes B" is not "B serializes A"), and the relation type at the midpoint
    /// when the selection makes it worth the ink.
    private func draw(
        _ edge: KnowledgeGraphSnapshot.Edge, in context: GraphicsContext,
        layout: GraphCanvasLayout, points: [String: KnowledgeGraphPoint]
    ) {
        guard let fromUnit = points[edge.from], let toUnit = points[edge.to] else { return }
        let from = layout.screenPoint(fromUnit), to = layout.screenPoint(toUnit)
        guard from != to else { return }
        let touchesSelection = model.selection == edge.from || model.selection == edge.to
        let touchesHover = hovered == edge.from || hovered == edge.to
        let emphasized = touchesSelection || touchesHover
        let color = emphasized ? Color.accentColor : KnowledgeGraphStyle.edgeColor
        let opacity = model.selection == nil
            ? (touchesHover ? 0.9 : 0.5)
            : (emphasized ? 0.95 : 0.14)

        // Stop the line at each badge's rim rather than under it, so the arrowhead is visible.
        let dx = to.x - from.x, dy = to.y - from.y
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 1 else { return }
        let ux = dx / length, uy = dy / length
        let tailInset = radius(of: edge.from, scale: layout.pointsPerUnit) + 3
        let headInset = radius(of: edge.to, scale: layout.pointsPerUnit) + 3
        let tail = CGPoint(x: from.x + ux * tailInset, y: from.y + uy * tailInset)
        let head = CGPoint(x: to.x - ux * headInset, y: to.y - uy * headInset)
        // Two badges closer together than their own radii: the line would run backwards, so skip it.
        guard (head.x - tail.x) * ux + (head.y - tail.y) * uy > 0 else { return }

        let width: CGFloat = emphasized ? 1.8 : 1
        var path = Path()
        path.move(to: tail)
        path.addLine(to: head)
        context.stroke(
            path, with: .color(color.opacity(opacity)),
            style: StrokeStyle(lineWidth: width, lineCap: .round))

        var arrow = Path()
        let wing: CGFloat = 7, spread: CGFloat = 0.42
        arrow.move(to: head)
        arrow.addLine(to: CGPoint(
            x: head.x - wing * (ux * cos(spread) - uy * sin(spread)),
            y: head.y - wing * (uy * cos(spread) + ux * sin(spread))))
        arrow.move(to: head)
        arrow.addLine(to: CGPoint(
            x: head.x - wing * (ux * cos(-spread) - uy * sin(-spread)),
            y: head.y - wing * (uy * cos(-spread) + ux * sin(-spread))))
        context.stroke(
            arrow, with: .color(color.opacity(opacity)),
            style: StrokeStyle(lineWidth: width, lineCap: .round))

        // Labelling every edge turns a connected graph into a wall of text, so the type shows only
        // for the selected (or hovered) entity's own edges — which is when you're asking what the
        // link *is*.
        guard emphasized, !edge.type.isEmpty else { return }
        let mid = CGPoint(x: (tail.x + head.x) / 2, y: (tail.y + head.y) / 2)
        let text = context.resolve(
            Text(edge.type).font(.system(size: 9, weight: .medium)).foregroundStyle(color))
        let size = text.measure(in: CGSize(width: 240, height: 40))
        let box = CGRect(
            x: mid.x - size.width / 2 - 4, y: mid.y - size.height / 2 - 2,
            width: size.width + 8, height: size.height + 4)
        context.fill(
            Path(roundedRect: box, cornerRadius: 4),
            with: .color(KnowledgeGraphStyle.labelBackground))
        context.draw(text, at: mid, anchor: .center)
    }

    /// What a pointer press turned out to be. A nil `node` means it landed on empty canvas and is
    /// panning.
    private struct GestureState {
        var node: String?
        var panOrigin: CGSize
    }
}

// MARK: - Framing

/// Which part of the layout's unit space the canvas is looking at: the middle of the content, and
/// half its extent.
///
/// Kept as view state rather than derived per frame because it is *eased* — the simulation's extent
/// changes on every step while it settles, and snapping the zoom to each new extent would make the
/// whole picture shimmer.
private struct GraphFraming: Equatable {
    var center = CGPoint.zero
    /// Half the content's widest extent, in unit space. Floored, so a single node or a perfectly
    /// collinear graph doesn't ask for infinite magnification.
    var halfExtent: CGFloat = 1

    static func fitting(_ positions: some Collection<KnowledgeGraphPoint>) -> GraphFraming {
        guard !positions.isEmpty else { return GraphFraming() }
        var minX = Double.infinity, maxX = -Double.infinity
        var minY = Double.infinity, maxY = -Double.infinity
        for point in positions {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return GraphFraming(
            center: CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2),
            halfExtent: CGFloat(max(0.35, max(maxX - minX, maxY - minY) / 2)))
    }

    /// A step toward `target` — fast enough to keep up with a settling layout, slow enough that the
    /// reframing reads as a camera move rather than a jump.
    func eased(toward target: GraphFraming) -> GraphFraming {
        let rate: CGFloat = 0.1
        return GraphFraming(
            center: CGPoint(
                x: center.x + (target.center.x - center.x) * rate,
                y: center.y + (target.center.y - center.y) * rate),
            halfExtent: halfExtent + (target.halfExtent - halfExtent) * rate)
    }
}

/// The complete unit-space ⇄ screen transform for one draw: the auto-framing, the reader's zoom, and
/// the reader's pan.
private struct GraphCanvasLayout: Equatable {
    var size: CGSize
    var framing: GraphFraming
    var zoom: CGFloat
    var pan: CGSize

    /// Room the framing leaves around the graph, so a rim node's badge *and* its caption stay
    /// on-canvas at zoom 1.
    private static let inset = CGSize(width: 66, height: 46)

    /// Points per unit, after fitting the framed extent into the canvas. Kept square (one scale for
    /// both axes) so a wide window doesn't stretch the graph into an ellipse.
    var pointsPerUnit: CGFloat {
        let usableWidth = max(40, size.width - 2 * Self.inset.width)
        let usableHeight = max(40, size.height - 2 * Self.inset.height)
        return min(usableWidth, usableHeight) / (2 * max(framing.halfExtent, 0.01)) * zoom
    }

    func screenPoint(_ point: KnowledgeGraphPoint) -> CGPoint {
        let scale = pointsPerUnit
        return CGPoint(
            x: size.width / 2 + (CGFloat(point.x) - framing.center.x) * scale + pan.width,
            y: size.height / 2 + (CGFloat(point.y) - framing.center.y) * scale + pan.height)
    }

    func unitPoint(_ point: CGPoint) -> KnowledgeGraphPoint {
        let scale = max(pointsPerUnit, 0.0001)
        return KnowledgeGraphPoint(
            x: Double((point.x - pan.width - size.width / 2) / scale + framing.center.x),
            y: Double((point.y - pan.height - size.height / 2) / scale + framing.center.y))
    }
}

// MARK: - Scroll wheel

/// Delivers scroll-wheel and trackpad-scroll events to a SwiftUI canvas, with the location they
/// landed at in the canvas's own coordinates.
///
/// SwiftUI has no scroll hook outside a `ScrollView`, and a plain `NSViewRepresentable` sibling
/// never sees the event: AppKit routes it from the view the pointer *hit* — the hosting view drawing
/// the canvas — and then up the responder chain, never sideways into a subview. So this installs a
/// local event monitor and claims the scrolls that landed inside its own frame, which works no
/// matter who is drawn on top of it.
private struct ScrollWheelReader: NSViewRepresentable {
    /// Returns true when it consumed the event, which stops it propagating any further.
    let onScroll: (NSEvent, CGPoint) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.onScroll = onScroll
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.stopMonitoring()
    }

    final class MonitorView: NSView {
        var onScroll: ((NSEvent, CGPoint) -> Bool)?
        // Read once from the nonisolated `deinit` to unregister, matching how the notification
        // observers in `VMMonitorPanel` are handled.
        private nonisolated(unsafe) var monitor: Any?

        /// Top-left origin, so a hit location can be handed to SwiftUI without flipping it.
        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                // The isolated body answers "did we take it?" rather than handing the event back:
                // `NSEvent` is explicitly non-Sendable, so it cannot cross `assumeIsolated`'s return.
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    guard let self, let window = self.window, event.window === window else {
                        return false
                    }
                    let local = self.convert(event.locationInWindow, from: nil)
                    guard self.bounds.contains(local) else { return false }
                    return self.onScroll?(event, local) ?? false
                }
                return consumed ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

// MARK: - Legend

/// Which color is which type. Only shown for graphs with more than one type — a single-type graph's
/// legend says nothing the canvas doesn't.
private struct KnowledgeGraphLegend: View {
    let snapshot: KnowledgeGraphSnapshot

    var body: some View {
        let types = snapshot.types
        if types.count > 1 {
            FlowLayout(spacing: 8) {
                ForEach(types, id: \.self) { type in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(KnowledgeGraphStyle.color(forType: type))
                            .frame(width: 8, height: 8)
                        Text(KnowledgeGraphStyle.typeLabel(type))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
            }
        }
    }
}

// MARK: - Style

/// One place that decides how a knowledge type looks, so the list row, the canvas badge and the
/// legend can never disagree.
///
/// Types are free-form strings the agent invents (`component`, `decision`, `convention`, `gotcha`,
/// …), so the mapping can't be an exhaustive switch. The common ones from docs/KNOWLEDGE_GRAPH.md
/// get a hand-picked color and glyph; anything else is assigned one deterministically from the
/// type's own text, so a project that invents `runbook` still gets a stable identity for it.
enum KnowledgeGraphStyle {
    static let edgeColor = Color.secondary
    static let labelBackground = Color(nsColor: .windowBackgroundColor).opacity(0.85)

    /// The palette unknown types are hashed into — deliberately not the full spectrum, so
    /// neighboring types stay distinguishable.
    private static let palette: [Color] = [
        .purple, .teal, .indigo, .pink, .mint, .brown, .cyan,
    ]

    static func typeLabel(_ type: String) -> String {
        type.isEmpty ? "untyped" : type
    }

    /// The same name, with zero-width spaces marking where it may be broken across lines.
    ///
    /// Entity names are identifiers, not prose — `KnowledgeGraphViewer`, `nucleic-updates`,
    /// `Sources/NucleicApp` — and a text layout offered one unbreakable word can only truncate it.
    /// Marking the case changes and the separators gives it somewhere to wrap, so a caption under a
    /// node reads as two or three short lines instead of `Knowl…iewer`. The inserted character is
    /// zero-width and non-printing, so the name still *reads* as itself.
    static func wrappable(_ name: String) -> String {
        let zeroWidthSpace: Character = "\u{200B}"
        var result = ""
        result.reserveCapacity(name.count * 2)
        var previous: Character?
        for character in name {
            if let previous, !previous.isWhitespace, !character.isWhitespace {
                // Break *after* a separator and *before* a capital or a digit run — which is where a
                // reader's eye already splits an identifier.
                let boundary = (previous.isLowercase && character.isUppercase)
                    || (previous.isLetter && character.isNumber)
                    || "-_./:\\@+".contains(previous)
                if boundary { result.append(zeroWidthSpace) }
            }
            result.append(character)
            previous = character
        }
        return result
    }

    static func color(forType type: String) -> Color {
        switch type.lowercased() {
        case "": return .secondary
        case "component": return .blue
        case "decision": return .orange
        case "convention": return .green
        case "gotcha": return .red
        case "reference": return .gray
        case "person": return .yellow
        default: return palette[stableIndex(type, count: palette.count)]
        }
    }

    static func symbol(forType type: String) -> String {
        switch type.lowercased() {
        case "": return "circle.dashed"
        case "component": return "cube"
        case "decision": return "signpost.right"
        case "convention": return "ruler"
        case "gotcha": return "exclamationmark.triangle"
        case "reference": return "link"
        case "person": return "person"
        default: return "tag"
        }
    }

    /// A stable index from a string. `String.hashValue` is seeded per process, so the same type
    /// would change color between launches — this is a plain sum over the scalars instead, which
    /// is weak as a hash and perfectly adequate as a palette pick.
    private static func stableIndex(_ value: String, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var total = 0
        for scalar in value.lowercased().unicodeScalars { total = (total &* 31 &+ Int(scalar.value)) % 100_003 }
        return abs(total) % count
    }
}

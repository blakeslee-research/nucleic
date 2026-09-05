import AppKit
import Foundation
import NucleicCore
import simd

/// Everything the graph picture *is*, short of the pixels: the live layout, the camera, what is
/// selected, hovered, pinned and filtered, and the rules that turn a pointer gesture into a change
/// to one of those. The Metal renderer (`KnowledgeGraphRenderer`) asks this for a ``frame(...)``
/// once per redraw and draws exactly what it is handed; it decides nothing.
///
/// Splitting it this way keeps the visual encoding — which node is dimmed, which edge is
/// emphasized, which names are worth a label at this angle — in plain Swift that a test can call
/// with a viewport size and no GPU. The renderer is then a thin, replaceable thing.
///
/// ## How the picture reads
///
/// * **Position** is the layout: connected groups as separate balls, the loose cloud beside them.
/// * **Color** is the entity's type, from ``KnowledgeGraphStyle``, the same in the list and legend.
/// * **Size** is how much is recorded about the entity — the layout's own sphere, so no two overlap.
/// * **Depth** is cued three ways at once, because a flat screen offers none for free: perspective
///   (near spheres are larger), fog (far spheres fade toward the background), and motion — the
///   reader turns the picture, and the renderer keeps that cheap enough to do constantly.
/// * **Focus and context** on selection: the selected entity and its neighbors stay at full
///   strength and everything else recedes toward the background, so a dense graph answers "what
///   does this connect to?" without hiding the rest of the shape. Filtering dims the same way.
/// * **Direction** of a relation is an arrowhead at its head end, sized in pixels so it reads at any
///   zoom, and a line that brightens from tail to head.
/// * **Names** are rationed by ``KnowledgeGraphLabels`` in screen space, nearer band first, so the
///   labels that survive are on the most connected node in each patch of the picture that is in
///   front of the pivot — and zooming in earns more of them.
@MainActor
@Observable
final class KnowledgeGraphScene {
    // MARK: Observable state (what the SwiftUI chrome shows)

    /// The entity under the pointer, for the tooltip.
    private(set) var hovered: String?
    /// How many nodes the reader has parked, for the "Release N" button.
    private(set) var pinnedCount = 0
    /// Cleared the first time the reader touches the picture; the hint about how to turn it goes
    /// away with it.
    private(set) var hasInteracted = false
    /// A slow turn while nobody is touching the picture. On by default because motion is the depth
    /// cue that needs no explanation; it stops on the first drag and can be switched back on.
    var autoRotates = true {
        didSet { onChange?() }
    }
    /// True when the renderer failed to come up — no Metal device, or the shaders didn't compile —
    /// so the chrome can say so instead of showing a blank.
    var rendererFailure: String?

    // MARK: Model state (heavy, not observed)

    @ObservationIgnored private(set) var sim = KnowledgeGraphSimulation()
    @ObservationIgnored private(set) var snapshot = KnowledgeGraphSnapshot()
    @ObservationIgnored private var adoptedSeed: [String: KnowledgeGraphPoint] = [:]
    @ObservationIgnored private var nodesByName: [String: KnowledgeGraphSnapshot.Node] = [:]
    /// Adjacency, for focus-and-context: which entities keep full strength when one is selected.
    @ObservationIgnored private var neighbors: [String: Set<String>] = [:]
    @ObservationIgnored private(set) var selection: String?
    @ObservationIgnored private var filterTokens: [String] = []
    @ObservationIgnored private var typeFilter: String?
    @ObservationIgnored private(set) var camera = KnowledgeGraphCamera()
    /// Where an explicit camera move — a focus or a reveal — is heading. Eased toward, then dropped.
    @ObservationIgnored private var cameraTarget: KnowledgeGraphCamera?
    /// Once the reader has zoomed or panned, the picture stops reframing itself — being yanked
    /// back to "fit" while reading one corner is the most irritating thing a graph view does.
    @ObservationIgnored private var isManuallyFramed = false
    @ObservationIgnored private(set) var bounds = KnowledgeGraphBounds()
    @ObservationIgnored private var lastTick: TimeInterval?
    @ObservationIgnored private var drag: Drag?
    @ObservationIgnored private var dragStart: CGPoint = .zero
    @ObservationIgnored private var dragMoved = false
    /// Asked to redraw when something changed while the renderer is idle. Set by the renderer.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Called with the entity the reader clicked, or nil when the click cleared the selection.
    @ObservationIgnored var onSelect: ((String?) -> Void)?
    /// The selection this picture last asked for, until the model hands it back through
    /// ``setSelection(_:)``. A click here already has its entity in view, so the reveal that an
    /// *external* selection triggers (from the list or the inspector) must not fire for it — and
    /// the model's answer arrives a SwiftUI update later, not inside the click.
    @ObservationIgnored private var requestedSelection: String??

    /// What a pointer press turned out to be.
    private enum Drag {
        /// Moving a node in the plane through it parallel to the screen, and parking it there.
        case node(name: String, depth: Float)
        case orbit
        case pan
    }

    /// How much of the room the layout reserves for a node its sphere actually fills.
    ///
    /// Well under one, and the number that decides whether the picture can be seen *into*. The
    /// layout packs a cluster's separation-spheres to about 55% of its ball, and a ball of opaque
    /// spheres at that density is a solid from the outside: only its surface layer shows, and
    /// every relation is hidden behind it. Drawn at 55% of their room, the spheres take about 9%
    /// of the volume, a sight line through the middle of a 300-entity graph meets a quarter of a
    /// sphere on average, and the edges — the structure the picture exists to show — are what the
    /// eye lands on. The room a node is not drawn into is still its own: labels and arrowheads land
    /// in it, and nothing else does.
    static let sphereFill: Float = 0.55
    /// The largest a *typical* node is drawn, as a radius in points at the pivot's depth. The
    /// layout gives a small graph enormous room per node — five entities share the whole ball —
    /// and drawn at that size they would be discs a quarter of the frame across. This is the
    /// natural size the flat canvas used for a badge; a node with more recorded about it is
    /// allowed proportionally more, so the size encoding survives the cap.
    static let naturalRadiusPoints: Float = 17
    /// Yaw/pitch per point of drag. About a half-turn across a typical canvas width.
    private static let orbitRate: Float = 0.0075
    /// Auto-rotation, radians per second — a full turn in about fifty seconds, slow enough to read
    /// labels off a moving picture.
    private static let autoRotateRate: Float = 0.12
    private static let clickSlop: CGFloat = 4

    // MARK: - Graph changes

    /// Hand the current snapshot to the simulation, seeded by the model's one-shot layout.
    ///
    /// Deferred until the seed covers the snapshot, because those two land one `await` apart: a sync
    /// run against a half-stale seed would drop a brand-new entity on the rim instead of where the
    /// deterministic layout wanted it. The seed always catches up, so this is a wait, not a skip.
    func adopt(snapshot: KnowledgeGraphSnapshot, seed: [String: KnowledgeGraphPoint]) {
        guard seed.count >= snapshot.nodes.count else { return }
        // The bridge calls this on every SwiftUI update, most of which changed the selection or
        // the filter and not the graph; a sync against an unchanged graph is harmless but not free.
        guard snapshot != self.snapshot || seed != adoptedSeed || sim.isEmpty != snapshot.isEmpty else { return }
        adoptedSeed = seed
        let wasEmpty = sim.isEmpty
        self.snapshot = snapshot
        nodesByName = Dictionary(
            snapshot.nodes.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var adjacency: [String: Set<String>] = [:]
        for edge in snapshot.edges where edge.from != edge.to {
            adjacency[edge.from, default: []].insert(edge.to)
            adjacency[edge.to, default: []].insert(edge.from)
        }
        neighbors = adjacency
        sim.sync(with: snapshot, seed: seed)
        pinnedCount = sim.pinnedNames.count
        if let hovered, nodesByName[hovered] == nil { self.hovered = nil }
        refreshBounds()
        // A picture appearing from nothing snaps to fit; one that grew eases there.
        if wasEmpty, !isManuallyFramed {
            camera = fitted(camera, aspect: 1.6)
        }
        onChange?()
    }

    func setSelection(_ name: String?) {
        guard selection != name else { return }
        selection = name
        let fromPicture = requestedSelection == .some(name)
        requestedSelection = nil
        // A selection made elsewhere — the list, or a relation row in the inspector — is a request
        // to *see* that entity, so the camera turns to put it in the middle. A click on the picture
        // already has it in view and must not yank the camera around.
        if let name, !fromPicture, sim.position(of: name) != nil {
            focus(on: name)
        }
        onChange?()
    }

    /// Ask the model for a selection on the reader's behalf, remembering that it was this picture
    /// asking.
    private func request(_ name: String?) {
        requestedSelection = .some(name)
        onSelect?(name)
    }

    func setFilter(query: String, type: String?) {
        let tokens = KnowledgeGraphFilter.tokens(query)
        guard tokens != filterTokens || type != typeFilter else { return }
        filterTokens = tokens
        typeFilter = type
        onChange?()
    }

    /// Throw the live positions away and start again from the deterministic layout.
    func resetLayout(seed: [String: KnowledgeGraphPoint]) {
        sim.reset(to: snapshot, seed: seed)
        pinnedCount = 0
        refreshBounds()
        fit()
    }

    func releasePins() {
        sim.unpinAll()
        pinnedCount = 0
        onChange?()
    }

    private func matchesFilter(_ node: KnowledgeGraphSnapshot.Node) -> Bool {
        KnowledgeGraphFilter.matches(node, tokens: filterTokens, type: typeFilter)
    }

    private func refreshBounds() {
        var centers: [SIMD3<Float>] = []
        var radii: [Float] = []
        centers.reserveCapacity(sim.nodeCount)
        radii.reserveCapacity(sim.nodeCount)
        sim.forEachNode { _, point, radius in
            centers.append(SIMD3(Float(point.x), Float(point.y), Float(point.z)))
            radii.append(Float(radius))
        }
        bounds = KnowledgeGraphBounds.fitting(centers, radii: radii)
    }

    // MARK: - Time

    /// Advance the picture to `now`: step the layout if it is still moving, ease the camera toward
    /// wherever it is heading, and turn slowly if nobody is holding it. Returns whether anything
    /// is still in motion — the renderer keeps drawing continuously while it is, and otherwise
    /// draws only on demand.
    func advance(now: TimeInterval, viewport: CGSize) -> Bool {
        let dt = Float(min(max(now - (lastTick ?? now), 0), 0.1))
        lastTick = now
        var animating = false

        if !sim.isSettled {
            sim.step(Double(dt))
            refreshBounds()
            animating = true
        }

        let aspect = Float(viewport.width / max(viewport.height, 1))
        if let target = cameraTarget {
            camera = camera.eased(toward: target, rate: ease(dt, speed: 7))
            if camera.isSettled(against: target) {
                camera = target
                cameraTarget = nil
            } else {
                animating = true
            }
        } else if !isManuallyFramed {
            // Auto-framing follows the settling layout as a slow camera pull-back rather than a
            // shimmer: the extent changes on every step, and snapping to each would flicker.
            let target = fitted(camera, aspect: aspect)
            if !camera.isSettled(against: target) {
                camera = camera.eased(toward: target, rate: ease(dt, speed: 5))
                animating = true
            }
        }

        if autoRotates, drag == nil, !sim.isEmpty {
            camera.yaw += Self.autoRotateRate * dt
            animating = true
        }
        return animating
    }

    /// The share of a gap to close over `dt` for an exponential ease with the given speed, so the
    /// ease runs at the same pace on a 60 Hz display and a 120 Hz one.
    private func ease(_ dt: Float, speed: Float) -> Float {
        1 - exp(-speed * dt)
    }

    /// `camera`, moved to where the whole graph fits. Orientation is kept: fitting is about where
    /// the pivot is and how far back the eye sits, never about which side is being looked at.
    private func fitted(_ camera: KnowledgeGraphCamera, aspect: Float) -> KnowledgeGraphCamera {
        var result = camera
        result.pivot = bounds.center
        result.distance = KnowledgeGraphCamera.fittingDistance(radius: bounds.radius, aspect: aspect)
        return result
    }

    // MARK: - Camera commands

    func fit() {
        isManuallyFramed = false
        cameraTarget = nil
        onChange?()
    }

    /// Turn the camera to put `name` in the middle of the frame, keeping the distance unless the
    /// reader is so far out that the entity would be a speck.
    func focus(on name: String) {
        guard let point = sim.position(of: name) else { return }
        var target = camera
        target.pivot = SIMD3(Float(point.x), Float(point.y), Float(point.z))
        target.distance = min(camera.distance, max(bounds.radius * 1.4, 0.5))
        cameraTarget = target
        isManuallyFramed = true
        onChange?()
    }

    func zoom(by factor: Float) {
        dolly(by: factor, at: nil, viewport: nil)
    }

    /// Move the eye toward or away from the pivot. With an anchor, whatever sits under it stays
    /// under it — otherwise zooming walks the thing you were reading off the edge of the frame.
    private func dolly(by factor: Float, at anchor: CGPoint?, viewport: CGSize?) {
        let floor = max(bounds.radius * 0.05, 0.02)
        let ceiling = max(bounds.radius * 12, 2)
        let requested = min(max(camera.distance * factor, floor), ceiling)
        let applied = requested / camera.distance
        guard abs(applied - 1) > 1e-5 else { return }
        if let anchor, let viewport {
            let under = camera.unproject(anchor, depth: camera.distance, viewport: viewport)
            camera.pivot += (under - camera.pivot) * (1 - applied)
        }
        camera.distance = requested
        isManuallyFramed = true
        cameraTarget = nil
        onChange?()
    }

    private func orbit(by delta: CGSize) {
        camera.yaw -= Float(delta.width) * Self.orbitRate
        camera.pitch = min(
            max(camera.pitch + Float(delta.height) * Self.orbitRate, -KnowledgeGraphCamera.pitchLimit),
            KnowledgeGraphCamera.pitchLimit)
        onChange?()
    }

    /// Slide the pivot in the plane of the screen by a pointer movement, so the picture follows the
    /// pointer.
    private func pan(by delta: CGSize, viewport: CGSize) {
        let scale = camera.pointsPerUnit(atDepth: camera.distance, viewportHeight: Float(viewport.height))
        camera.pivot -= camera.right * (Float(delta.width) / scale)
        camera.pivot += camera.up * (Float(delta.height) / scale)
        isManuallyFramed = true
        cameraTarget = nil
        onChange?()
    }

    private func noteInteraction() {
        if !hasInteracted { hasInteracted = true }
        if autoRotates { autoRotates = false }
    }

    // MARK: - Node size

    /// How big to draw a node whose layout radius is `radius`, in unit space: inside the room the
    /// layout reserved, and no bigger than its natural size at the pivot's depth (see
    /// ``naturalRadiusPoints``). One rule for the frame, the picking and the label offsets, so
    /// what the reader clicks on is exactly what they see.
    private func drawnRadius(layout radius: Double, viewport: CGSize) -> Float {
        let typical = Float(max(sim.typicalNodeRadius, 1e-6))
        let atPivot = camera.pointsPerUnit(atDepth: camera.distance, viewportHeight: Float(viewport.height))
        let cap = Self.naturalRadiusPoints / max(atPivot, 1e-4) * (Float(radius) / typical)
        return min(Float(radius) * Self.sphereFill, cap)
    }

    // MARK: - Pointer

    /// The entity under a point, or nil. Picks the *nearest to the eye* among those whose sphere
    /// contains the point, so clicking where two overlap selects the one in front — which is the
    /// one the reader can see.
    func pick(at point: CGPoint, viewport: CGSize) -> String? {
        var best: (name: String, depth: Float, distance: CGFloat)?
        let height = Float(viewport.height)
        sim.forEachNode { name, position, radius in
            let world = SIMD3<Float>(Float(position.x), Float(position.y), Float(position.z))
            let (screen, depth) = camera.project(world, viewport: viewport)
            guard depth > 0.01 else { return }
            let radiusPoints = CGFloat(
                drawnRadius(layout: radius, viewport: viewport)
                    * camera.pointsPerUnit(atDepth: depth, viewportHeight: height))
            // A generous floor on the target, so a sphere perspective has shrunk to a dot is still
            // something a pointer can land on.
            let target = max(11, radiusPoints + 3)
            let distance = hypot(point.x - screen.x, point.y - screen.y)
            guard distance <= target else { return }
            if let current = best {
                let nearer = depth < current.depth - 1e-5
                let sameDepth = abs(depth - current.depth) <= 1e-5
                guard nearer || (sameDepth && distance < current.distance) else { return }
            }
            best = (name, depth, distance)
        }
        return best?.name
    }

    func hover(at point: CGPoint?, viewport: CGSize) {
        let name = point.flatMap { pick(at: $0, viewport: viewport) }
        guard name != hovered else { return }
        hovered = name
        onChange?()
    }

    /// A press begins one of three gestures depending on what is under it: a node is dragged (and
    /// parked where it lands), empty space orbits, and empty space with Shift held — or the
    /// secondary button — pans.
    func pointerDown(at point: CGPoint, viewport: CGSize, pans: Bool) {
        noteInteraction()
        dragStart = point
        dragMoved = false
        if !pans, let name = pick(at: point, viewport: viewport),
            let position = sim.position(of: name)
        {
            let world = SIMD3<Float>(Float(position.x), Float(position.y), Float(position.z))
            drag = .node(name: name, depth: camera.project(world, viewport: viewport).depth)
        } else {
            drag = pans ? .pan : .orbit
        }
    }

    func pointerDragged(to point: CGPoint, delta: CGSize, viewport: CGSize) {
        guard let drag else { return }
        if !dragMoved,
            abs(point.x - dragStart.x) + abs(point.y - dragStart.y) >= Self.clickSlop
        {
            dragMoved = true
        }
        switch drag {
        case .node(let name, let depth):
            let world = camera.unproject(point, depth: depth, viewport: viewport)
            sim.pin(name, at: KnowledgeGraphPoint(x: Double(world.x), y: Double(world.y), z: Double(world.z)))
            pinnedCount = sim.pinnedNames.count
            onChange?()
        case .orbit:
            orbit(by: delta)
        case .pan:
            pan(by: delta, viewport: viewport)
        }
    }

    /// A press that never moved is a click on whatever it was over; a double click on a node turns
    /// the camera to it.
    func pointerUp(at point: CGPoint, viewport: CGSize, clickCount: Int) {
        let press = drag
        drag = nil
        guard !dragMoved else { return }
        var name: String?
        if case .node(let dragged, _) = press { name = dragged } else { name = pick(at: point, viewport: viewport) }
        if let name {
            if clickCount >= 2 {
                if selection != name { request(name) }
                focus(on: name)
            } else {
                request(selection == name ? nil : name)
            }
        } else if clickCount < 2 {
            request(nil)
        }
    }

    /// Trackpad scrolling pans; a mouse wheel — or any scroll with ⌘/⌥ held — zooms. The two are
    /// told apart by `precise`, which is exactly the "this came from a trackpad" bit, so each input
    /// device does what its users expect of it.
    func scroll(deltaX: CGFloat, deltaY: CGFloat, precise: Bool, zooms: Bool, at point: CGPoint, viewport: CGSize) {
        noteInteraction()
        if zooms || !precise {
            guard deltaY != 0 else { return }
            let rate: CGFloat = precise ? 0.006 : 0.06
            dolly(by: Float(exp(-deltaY * rate)), at: point, viewport: viewport)
        } else {
            guard deltaX != 0 || deltaY != 0 else { return }
            pan(by: CGSize(width: deltaX, height: deltaY), viewport: viewport)
        }
    }

    /// A pinch. `magnification` is the change since the last event, so it applies to the current
    /// distance rather than compounding over the gesture.
    func magnify(by magnification: CGFloat, at point: CGPoint, viewport: CGSize) {
        noteInteraction()
        dolly(by: Float(1 / (1 + magnification)), at: point, viewport: viewport)
    }

    /// Arrow keys turn the picture in steps — for readers who would rather not drag, and for
    /// nudging the angle exactly.
    func turn(yawSteps: Int, pitchSteps: Int) {
        noteInteraction()
        orbit(by: CGSize(width: CGFloat(-yawSteps) * 24, height: CGFloat(pitchSteps) * 24))
    }

    // MARK: - Frame

    /// What to draw, for a viewport of `viewport` points. Everything visual is decided here: sphere
    /// colors already dimmed for filter and focus, edges already weighted, labels already rationed.
    func frame(viewport: CGSize, palette: inout KnowledgeGraphPalette) -> KnowledgeGraphFrame {
        let aspect = Float(viewport.width / max(viewport.height, 1))
        var frame = KnowledgeGraphFrame(
            view: camera.viewMatrix,
            projection: camera.projectionMatrix(aspect: aspect, contentRadius: bounds.radius),
            contentRadius: bounds.radius)
        guard !sim.isEmpty else { return frame }

        // Fog brackets the content: nothing in the front third fades, and the far rim recedes most.
        let centerDepth = simd_dot(bounds.center - camera.position, camera.forward)
        frame.fogNear = max(centerDepth - bounds.radius * 0.5, 0.01)
        frame.fogFar = centerDepth + bounds.radius * 1.15
        func fog(_ depth: Float) -> Float {
            let t = (depth - frame.fogNear) / max(frame.fogFar - frame.fogNear, 1e-4)
            let clamped = min(max(t, 0), 1)
            return clamped * clamped * (3 - 2 * clamped)
        }

        let neighborhood = selection.flatMap { neighbors[$0] } ?? []
        let inFocus = { (name: String) -> Bool in
            guard let selected = self.selection else { return true }
            return name == selected || neighborhood.contains(name)
        }

        // Nodes, gathered with what the edges and labels need to know about them.
        struct Placed {
            var world: SIMD3<Float>
            var radius: Float
            var screen: CGPoint
            var depth: Float
            var alpha: Float
        }
        var placed: [String: Placed] = [:]
        placed.reserveCapacity(sim.nodeCount)
        var nodes: [(depth: Float, node: KnowledgeGraphFrame.Node)] = []
        nodes.reserveCapacity(sim.nodeCount)
        let height = Float(viewport.height)
        sim.forEachNode { name, position, radius in
            guard let node = nodesByName[name] else { return }
            let world = SIMD3<Float>(Float(position.x), Float(position.y), Float(position.z))
            // The selection is drawn a little larger: the one node the reader is asking about has
            // to be findable in a picture of hundreds after the camera has turned.
            let drawn = drawnRadius(layout: radius, viewport: viewport) * (name == selection ? 1.25 : 1)
            let (screen, depth) = camera.project(world, viewport: viewport)

            var alpha: Float = matchesFilter(node) ? 1 : 0.22
            if !inFocus(name) { alpha *= 0.42 }
            placed[name] = Placed(world: world, radius: drawn, screen: screen, depth: depth, alpha: alpha)

            let tint = palette.color(forType: node.type)
            // Dimming is done by pulling the color toward the background rather than with
            // transparency, so spheres stay opaque and never need sorting against each other.
            let color = simd_mix(palette.background, tint, SIMD4(repeating: alpha))
            var ring = SIMD4<Float>(0, 0, 0, 0)
            if name == selection {
                ring = SIMD4(palette.accent.x, palette.accent.y, palette.accent.z, 3)
            } else if name == hovered {
                ring = SIMD4(palette.text.x, palette.text.y, palette.text.z, 1.6)
            } else if sim.isPinned(name) {
                ring = SIMD4(palette.accent.x, palette.accent.y, palette.accent.z, 1.3)
            }
            nodes.append((
                depth,
                KnowledgeGraphFrame.Node(
                    position: SIMD4(world.x, world.y, world.z, drawn),
                    color: SIMD4(color.x, color.y, color.z, 1),
                    ring: ring)))
        }
        // Back to front, so the soft anti-aliased rim of a near sphere blends over the far one
        // behind it instead of punching a halo through it.
        nodes.sort { $0.depth > $1.depth }
        frame.nodes = nodes.map { $0.node }

        // Edges.
        frame.edges.reserveCapacity(snapshot.edges.count)
        var emphasizedEdges: [(edge: KnowledgeGraphSnapshot.Edge, mid: SIMD3<Float>)] = []
        for edge in snapshot.edges {
            guard let tail = placed[edge.from], let head = placed[edge.to], edge.from != edge.to else { continue }
            let touchesSelection = selection == edge.from || selection == edge.to
            let touchesHover = hovered == edge.from || hovered == edge.to
            let emphasized = touchesSelection || touchesHover
            var opacity: Float = selection == nil
                ? (touchesHover ? 0.9 : 0.5)
                : (emphasized ? 0.95 : 0.12)
            if tail.alpha < 1 || head.alpha < 1 { opacity *= max(min(tail.alpha, head.alpha), 0.3) }
            let color = emphasized ? palette.accent : palette.edge
            frame.edges.append(KnowledgeGraphFrame.Edge(
                tail: SIMD4(tail.world.x, tail.world.y, tail.world.z, tail.radius),
                head: SIMD4(head.world.x, head.world.y, head.world.z, head.radius),
                color: SIMD4(color.x, color.y, color.z, opacity),
                params: SIMD4(emphasized ? 1.8 : 1.0, emphasized ? 9 : 6, 0.35, 0)))
            if emphasized, !edge.type.isEmpty {
                emphasizedEdges.append((edge, (tail.world + head.world) / 2))
            }
        }

        // Labels: rationed in screen space, nearer band first.
        let canvas = CGRect(origin: .zero, size: viewport)
        var candidates: [KnowledgeGraphLabels.Candidate] = []
        candidates.reserveCapacity(placed.count)
        for (name, place) in placed {
            guard place.depth > 0.01, let node = nodesByName[name] else { continue }
            candidates.append(KnowledgeGraphLabels.Candidate(
                name: name, center: place.screen,
                relationCount: node.relationCount, observationCount: node.observationCount,
                isForced: name == selection || name == hovered,
                isContext: selection != nil && neighborhood.contains(name),
                depthRank: place.depth > centerDepth ? 1 : 0))
        }
        let captioned: Set<String>? = snapshot.nodes.count > KnowledgeGraphLabels.declutterAbove
            ? KnowledgeGraphLabels.visible(candidates, in: canvas)
            : nil
        // Where text already is, so a relation's type is never printed over an entity's name.
        var occupied: [CGPoint] = []
        // Deterministic order, so the atlas is filled and the labels drawn in the same sequence
        // every frame.
        for candidate in candidates.sorted(by: { $0.name < $1.name })
        where captioned?.contains(candidate.name) ?? true {
            guard let place = placed[candidate.name] else { continue }
            let radiusPoints = place.radius * camera.pointsPerUnit(atDepth: place.depth, viewportHeight: height)
            var alpha = (1 - fog(place.depth) * 0.8) * (place.alpha < 1 ? max(place.alpha, 0.3) : 1)
            if candidate.isForced { alpha = 1 }
            let anchor = CGPoint(x: place.screen.x, y: place.screen.y + CGFloat(radiusPoints) + 4)
            occupied.append(CGPoint(x: anchor.x, y: anchor.y + 8))
            frame.labels.append(KnowledgeGraphFrame.Label(
                text: KnowledgeGraphStyle.wrappable(candidate.name),
                style: candidate.name == selection ? .captionEmphasized : .caption,
                anchor: anchor,
                placement: .below,
                color: palette.text,
                alpha: alpha))
        }
        // The relation type shows only on the selected (or hovered) entity's own edges — which is
        // when you're asking what the link *is*. Labelling every edge is a wall of text. A type
        // that would land on a name, or on another type, is left off: it would only print over it.
        for (edge, mid) in emphasizedEdges.sorted(by: { $0.edge.id < $1.edge.id }) {
            let (screen, depth) = camera.project(mid, viewport: viewport)
            guard depth > 0.01, canvas.insetBy(dx: -60, dy: -20).contains(screen) else { continue }
            guard !occupied.contains(where: {
                abs($0.x - screen.x) < 60 && abs($0.y - screen.y) < 18
            }) else { continue }
            occupied.append(screen)
            frame.labels.append(KnowledgeGraphFrame.Label(
                text: edge.type, style: .edge, anchor: screen, placement: .centered,
                color: palette.accent, alpha: 1 - fog(depth) * 0.5))
        }
        return frame
    }
}

// MARK: - Frame data

/// One redraw's worth of instances, in the layouts the shaders read. `Node` and `Edge` are copied
/// into GPU buffers verbatim, so they are built from `SIMD4<Float>` only: a `float4`'s size and
/// alignment agree between Swift and the Metal Shading Language, and nothing else needs to.
struct KnowledgeGraphFrame {
    struct Node {
        /// xyz = center in unit space, w = drawn radius.
        var position: SIMD4<Float>
        /// rgb, already pulled toward the background for dimming; a = 1.
        var color: SIMD4<Float>
        /// rgb = ring color, w = ring width in points (0 = no ring).
        var ring: SIMD4<Float>
    }

    struct Edge {
        /// xyz = tail center, w = tail sphere radius (the line starts at its rim).
        var tail: SIMD4<Float>
        /// xyz = head center, w = head sphere radius (the arrowhead ends at its rim).
        var head: SIMD4<Float>
        /// rgb + opacity.
        var color: SIMD4<Float>
        /// x = line width in points, y = arrowhead length in points, z = tail opacity as a share of
        /// the head's (the tail-to-head brightening that reads as direction), w unused.
        var params: SIMD4<Float>
    }

    enum LabelStyle: Hashable {
        case caption
        case captionEmphasized
        case edge
    }

    enum LabelPlacement {
        /// `anchor` is the top-center of the text.
        case below
        /// `anchor` is the middle of the text.
        case centered
    }

    struct Label {
        var text: String
        var style: LabelStyle
        var anchor: CGPoint
        var placement: LabelPlacement
        var color: SIMD4<Float>
        var alpha: Float
    }

    var view: simd_float4x4
    var projection: simd_float4x4
    var contentRadius: Float
    var fogNear: Float = 1
    var fogFar: Float = 2
    var nodes: [Node] = []
    var edges: [Edge] = []
    var labels: [Label] = []
}

/// The picture's colors as numbers, resolved once per appearance change rather than per frame.
struct KnowledgeGraphPalette {
    var background: SIMD4<Float>
    var edge: SIMD4<Float>
    var accent: SIMD4<Float>
    var text: SIMD4<Float>
    var plate: SIMD4<Float>
    private var typeColors: [String: SIMD4<Float>] = [:]
    private let appearance: NSAppearance

    init(appearance: NSAppearance) {
        self.appearance = appearance
        // The window background, tinted a shade toward the text color: the same "a little darker
        // (or lighter) than the window" the list's grouped rows sit on, so the picture reads as a
        // surface inside the window rather than a hole in it.
        let window = KnowledgeGraphStyle.rgba(NSColor.windowBackgroundColor, appearance: appearance)
        let label = KnowledgeGraphStyle.rgba(NSColor.labelColor, appearance: appearance)
        background = simd_mix(window, label, SIMD4(repeating: 0.06))
        background.w = 1
        edge = Self.composited(
            KnowledgeGraphStyle.rgba(NSColor.secondaryLabelColor, appearance: appearance), over: background)
        accent = KnowledgeGraphStyle.rgba(NSColor.controlAccentColor, appearance: appearance)
        text = label
        plate = window
    }

    mutating func color(forType type: String) -> SIMD4<Float> {
        if let cached = typeColors[type] { return cached }
        let resolved = Self.composited(
            KnowledgeGraphStyle.rgba(KnowledgeGraphStyle.color(forType: type), appearance: appearance),
            over: background)
        typeColors[type] = resolved
        return resolved
    }

    /// A semantic color's translucency, applied. The system's secondary colors are a label color
    /// at half strength — taken as opaque, the untyped bucket's `.secondary` would draw solid black
    /// spheres in light mode and solid white ones in dark; over the background they are the mid
    /// gray the list rows show.
    private static func composited(_ color: SIMD4<Float>, over background: SIMD4<Float>) -> SIMD4<Float> {
        var result = simd_mix(background, color, SIMD4(repeating: color.w))
        result.w = 1
        return result
    }
}

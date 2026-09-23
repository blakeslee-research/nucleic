import AppKit
import CoreGraphics
import Foundation
import NucleicCore
import Testing
import simd

@testable import NucleicApp

/// The graph picture's rules, exercised without a GPU: what a click lands on, how a selection
/// changes the picture, and what the camera does when asked to show something.
@Suite("Knowledge graph viewer — scene")
@MainActor
struct KnowledgeGraphSceneTests {
    private let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    private let viewport = CGSize(width: 900, height: 600)

    private func node(
        _ name: String, type: String = "component", observations: Int = 1, relations: Int = 0
    ) -> KnowledgeGraphSnapshot.Node {
        KnowledgeGraphSnapshot.Node(
            name: name, type: type, createdAt: stamp, updatedAt: stamp,
            observationCount: observations, anchorCount: 0, relationCount: relations)
    }

    private func edge(_ from: String, _ to: String, _ type: String = "relates_to")
        -> KnowledgeGraphSnapshot.Edge
    {
        KnowledgeGraphSnapshot.Edge(
            from: from, to: to, type: type, createdAt: stamp, createdBySession: nil)
    }

    private func sample() -> KnowledgeGraphSnapshot {
        KnowledgeGraphSnapshot(
            nodes: [
                node("Hub", relations: 3),
                node("SpokeA", relations: 1), node("SpokeB", relations: 1),
                node("SpokeC", type: "decision", relations: 1),
                node("Lonely", type: "gotcha"),
            ],
            edges: [edge("Hub", "SpokeA"), edge("Hub", "SpokeB"), edge("Hub", "SpokeC", "decides")],
            totalEntities: 5, totalRelations: 3, totalObservations: 5)
    }

    /// A graph with the structure the community pass exists to recover: tight rings of entities,
    /// each joined to the next by a single relation. One component, several obvious communities —
    /// the shape a mature project's graph has, and the one a component-only clustering flattens.
    private func clustered(communities: Int = 16, size: Int = 15) -> KnowledgeGraphSnapshot {
        var nodes: [KnowledgeGraphSnapshot.Node] = []
        var edges: [KnowledgeGraphSnapshot.Edge] = []
        var degree: [String: Int] = [:]
        func name(_ community: Int, _ index: Int) -> String { "C\(community)Node\(index)" }
        func link(_ a: String, _ b: String) {
            edges.append(edge(a, b))
            degree[a, default: 0] += 1
            degree[b, default: 0] += 1
        }
        for community in 0..<communities {
            for index in 0..<size {
                for step in 1...3 { link(name(community, index), name(community, (index + step) % size)) }
            }
            if community > 0 { link(name(community - 1, 0), name(community, 0)) }
        }
        for community in 0..<communities {
            for index in 0..<size {
                let entity = name(community, index)
                nodes.append(node(entity, observations: 1 + index % 5, relations: degree[entity] ?? 0))
            }
        }
        return KnowledgeGraphSnapshot(
            nodes: nodes, edges: edges, totalEntities: nodes.count, totalRelations: edges.count,
            totalObservations: nodes.reduce(0) { $0 + $1.observationCount })
    }

    /// A scene with `snapshot` adopted and settled, turning switched off so nothing moves under
    /// the assertions.
    private func settledScene(_ snapshot: KnowledgeGraphSnapshot) -> KnowledgeGraphScene {
        let scene = KnowledgeGraphScene()
        scene.autoRotates = false
        scene.adopt(snapshot: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        var now: TimeInterval = 0
        for _ in 0..<(15 * 60) {
            now += 1.0 / 60
            _ = scene.advance(now: now, viewport: viewport)
        }
        return scene
    }

    private func settledScene() -> KnowledgeGraphScene { settledScene(sample()) }

    private func palette() -> KnowledgeGraphPalette {
        KnowledgeGraphPalette(appearance: NSAppearance(named: .darkAqua) ?? NSAppearance.currentDrawing())
    }

    private func xyz(_ v: SIMD4<Float>) -> SIMD3<Float> { SIMD3(v.x, v.y, v.z) }

    private func screenPoint(of name: String, in scene: KnowledgeGraphScene) throws -> CGPoint {
        let position = try #require(scene.sim.position(of: name))
        return scene.camera.project(
            SIMD3(Float(position.x), Float(position.y), Float(position.z)), viewport: viewport).screen
    }

    // MARK: - Picking

    @Test func clickingASphereFindsIt() throws {
        let scene = settledScene()
        for name in ["Hub", "SpokeA", "Lonely"] {
            let point = try screenPoint(of: name, in: scene)
            #expect(scene.pick(at: point, viewport: viewport) == name)
        }
    }

    @Test func clickingEmptySpaceFindsNothing() {
        let scene = settledScene()
        #expect(scene.pick(at: CGPoint(x: 2, y: 2), viewport: viewport) == nil)
    }

    /// The picture comes to rest, and stays framed: every node lands inside the viewport once the
    /// auto-framing has caught up with the settled layout.
    @Test func theSettledPictureFitsTheFrame() throws {
        let scene = settledScene()
        #expect(scene.sim.isSettled)
        #expect(!scene.advance(now: 1000, viewport: viewport), "still animating after settling")
        for name in sample().nodes.map(\.name) {
            let point = try screenPoint(of: name, in: scene)
            #expect(CGRect(origin: .zero, size: viewport).contains(point), "\(name) is off-frame at \(point)")
        }
    }

    // MARK: - Focus and context

    @Test func selectingDimsEverythingButTheNeighborhood() throws {
        let scene = settledScene()
        var colors = palette()
        let plain = scene.frame(viewport: viewport, palette: &colors)
        scene.setSelection("Hub")
        let focused = scene.frame(viewport: viewport, palette: &colors)
        #expect(plain.nodes.count == 5 && focused.nodes.count == 5)

        // Nodes are handed over sorted by depth, so match them up by position.
        func brightness(_ node: KnowledgeGraphFrame.Node, against background: SIMD4<Float>) -> Float {
            simd_length(xyz(node.color) - xyz(background))
        }
        let lonely = try #require(scene.sim.position(of: "Lonely"))
        let lonelyWorld = SIMD3(Float(lonely.x), Float(lonely.y), Float(lonely.z))
        let before = try #require(plain.nodes.first { simd_length(xyz($0.position) - lonelyWorld) < 1e-5 })
        let after = try #require(focused.nodes.first { simd_length(xyz($0.position) - lonelyWorld) < 1e-5 })
        #expect(
            brightness(after, against: colors.background) < brightness(before, against: colors.background),
            "an entity unrelated to the selection kept full strength")

        let hub = try #require(scene.sim.position(of: "Hub"))
        let hubWorld = SIMD3(Float(hub.x), Float(hub.y), Float(hub.z))
        let selected = try #require(focused.nodes.first { simd_length(xyz($0.position) - hubWorld) < 1e-5 })
        #expect(selected.ring.w > 0, "the selected entity has no ring")
    }

    @Test func theSelectionsOwnEdgesAreEmphasizedAndLabelled() {
        let scene = settledScene()
        var colors = palette()
        scene.setSelection("Hub")
        let frame = scene.frame(viewport: viewport, palette: &colors)
        #expect(frame.edges.count == 3)
        #expect(frame.edges.allSatisfy { $0.color.w > 0.9 })
        let edgeLabels = frame.labels.filter { $0.style == .edge }.map(\.text)
        #expect(!edgeLabels.isEmpty, "the selection's relations are not labelled with their types")
        #expect(Set(edgeLabels).isSubset(of: ["relates_to", "decides"]))
        scene.setSelection("Lonely")
        let other = scene.frame(viewport: viewport, palette: &colors)
        #expect(other.edges.allSatisfy { $0.color.w < 0.2 }, "edges not touching the selection kept their weight")
    }

    /// A small graph names everything; the rationing only starts past `declutterAbove`.
    @Test func everyEntityIsNamedOnASmallGraph() {
        let scene = settledScene()
        var colors = palette()
        let frame = scene.frame(viewport: viewport, palette: &colors)
        let named = Set(frame.labels.filter { $0.style != .edge }.map(\.text))
        #expect(named.count == 5)
    }

    // MARK: - Group captions

    /// The complaint the captions exist to answer. At the zoom that fits a few hundred entities in
    /// the window, the rationing pass can name only a handful of them, and without captions the
    /// picture is an unlabelled ball. The gate is that measured share and not the drawn radius,
    /// which is what makes this hold on a graph whose beads are several points across — the case a
    /// radius threshold reads as roomy and the reader reads as anonymous.
    @Test func aFittedLargeGraphIsCaptionedByCommunity() {
        let scene = settledScene(clustered())
        var colors = palette()
        let frame = scene.frame(viewport: viewport, palette: &colors)
        let captions = frame.labels.filter { $0.style == .group }
        let names = frame.labels.filter { $0.style == .caption || $0.style == .captionEmphasized }
        #expect(names.count * 3 < scene.snapshot.nodes.count,
                "\(names.count) of \(scene.snapshot.nodes.count) names survived — nothing was rationed")
        #expect(captions.count >= 2,
                "\(captions.count) group captions on a \(scene.snapshot.nodes.count)-entity graph")
        // Each caption is its community's hub, and an entity belongs to one community, so no name
        // can be claimed twice.
        #expect(Set(captions.map(\.text)).count == captions.count)
    }

    /// A community caption already names its hub, so drawing the hub's own bead caption too would
    /// print the same text twice a plate or two apart — the reader reads it, looks for the second
    /// thing it must be naming, and finds the first one again.
    @Test func aCaptionedHubIsNotAlsoNamedUnderItsOwnBead() {
        let scene = settledScene(clustered())
        var colors = palette()
        let frame = scene.frame(viewport: viewport, palette: &colors)
        #expect(frame.labels.contains { $0.style == .group })
        let text = frame.labels.filter { $0.style != .edge }.map(\.text)
        #expect(Set(text).count == text.count, "a name is drawn twice: \(text.sorted())")
    }

    /// Zoom stays the level-of-detail control: once the reader is close enough that the names fit,
    /// the captions have nothing left to say and go.
    @Test func zoomingInTradesTheCaptionsBackForNames() {
        let scene = settledScene(clustered())
        var colors = palette()
        #expect(scene.frame(viewport: viewport, palette: &colors).labels.contains { $0.style == .group })
        scene.zoom(by: 0.06)
        let close = scene.frame(viewport: viewport, palette: &colors)
        #expect(!close.labels.contains { $0.style == .group },
                "the captions survived a zoom close enough to name what is left")
    }

    /// Hop focus leaves a neighborhood cut across communities, so captioning it would name clusters
    /// that are mostly not being drawn.
    @Test func hopFocusSuppressesTheCaptions() {
        let scene = settledScene(clustered())
        var colors = palette()
        #expect(scene.frame(viewport: viewport, palette: &colors).labels.contains { $0.style == .group })
        scene.setSelection("C4Node0")
        scene.setHopLimit(2)
        #expect(!scene.frame(viewport: viewport, palette: &colors).labels.contains { $0.style == .group })
    }

    // MARK: - Hop focus

    /// The one control that removes rather than dims. Everything within `hops` relations of the
    /// selection stays; the rest is not in the frame at all, which is the difference between "show
    /// me where this sits" (the filter) and "show me only this" (here).
    @Test func hopFocusKeepsExactlyTheNeighborhood() {
        let scene = settledScene()
        var colors = palette()
        scene.setSelection("SpokeA")

        scene.setHopLimit(1)
        let one = scene.frame(viewport: viewport, palette: &colors)
        #expect(one.nodes.count == 2, "1 hop from a spoke is the spoke and its hub")
        #expect(scene.hiddenByFocus == 3)

        scene.setHopLimit(2)
        let two = scene.frame(viewport: viewport, palette: &colors)
        #expect(two.nodes.count == 4, "2 hops reaches the hub's other spokes")
        #expect(scene.hiddenByFocus == 1, "the unrelated entity is still out")

        // The graph is only two hops deep, so asking for three cannot add anything.
        scene.setHopLimit(3)
        #expect(scene.frame(viewport: viewport, palette: &colors).nodes.count == 4)
    }

    /// An arrow to a node that is not being drawn is an arrow into nowhere. Both ends have to
    /// survive, or the relation goes with them.
    @Test func anEdgeNeedsBothItsEndsToSurvive() {
        let scene = settledScene()
        var colors = palette()
        scene.setSelection("SpokeA")
        scene.setHopLimit(1)
        let frame = scene.frame(viewport: viewport, palette: &colors)
        #expect(frame.edges.count == 1, "only Hub→SpokeA has both ends in a 1-hop ball")
        scene.setHopLimit(2)
        #expect(scene.frame(viewport: viewport, palette: &colors).edges.count == 3)
    }

    /// Picking reads the same visible set the frame does, so the reader can never select something
    /// that is not on the screen — a selection they could not have meant, and could not undo by
    /// looking for it.
    @Test func aHiddenEntityCannotBePicked() throws {
        let scene = settledScene()
        let lonely = try screenPoint(of: "Lonely", in: scene)
        #expect(scene.pick(at: lonely, viewport: viewport) == "Lonely")
        scene.setSelection("Hub")
        scene.setHopLimit(1)
        for name in sample().nodes.map(\.name) {
            let point = try screenPoint(of: name, in: scene)
            #expect(scene.pick(at: point, viewport: viewport) != "Lonely")
        }
    }

    /// Clearing the selection puts the graph back without forgetting the hop count — the reader
    /// picks another entity and gets the same depth of neighborhood around it.
    @Test func clearingTheSelectionRestoresTheWholeGraph() {
        let scene = settledScene()
        var colors = palette()
        scene.setSelection("Hub")
        scene.setHopLimit(1)
        #expect(scene.frame(viewport: viewport, palette: &colors).nodes.count == 4)
        scene.setSelection(nil)
        #expect(scene.hopLimit == 1, "the chosen depth was forgotten")
        #expect(scene.hiddenByFocus == 0)
        #expect(scene.frame(viewport: viewport, palette: &colors).nodes.count == 5)
        scene.setSelection("SpokeA")
        #expect(scene.frame(viewport: viewport, palette: &colors).nodes.count == 2)
    }

    /// Removing nine tenths of the graph is not a camera move the reader made, so the picture refits
    /// to what is left rather than stranding them zoomed into the space the rest used to occupy.
    @Test func focusingRefitsThePictureAroundWhatIsLeft() throws {
        let scene = settledScene()
        scene.setSelection("SpokeA")
        scene.setHopLimit(1)
        var now: TimeInterval = 1000
        for _ in 0..<600 {
            now += 1.0 / 60
            _ = scene.advance(now: now, viewport: viewport)
        }
        let bounds = CGRect(origin: .zero, size: viewport)
        for name in ["SpokeA", "Hub"] {
            #expect(try bounds.contains(screenPoint(of: name, in: scene)), "\(name) is off-frame")
        }
    }

    @Test func hopFocusDoesNothingWithoutASelection() {
        let scene = settledScene()
        var colors = palette()
        scene.setHopLimit(2)
        #expect(scene.hiddenByFocus == 0)
        #expect(scene.frame(viewport: viewport, palette: &colors).nodes.count == 5)
    }

    // MARK: - Camera

    /// Selecting from the list or the inspector turns the camera to the entity; clicking it in the
    /// picture does not.
    @Test func anExternalSelectionCentersTheEntity() throws {
        let scene = settledScene()
        let before = scene.camera
        scene.setSelection("Lonely")
        var now: TimeInterval = 1000
        for _ in 0..<300 {
            now += 1.0 / 60
            _ = scene.advance(now: now, viewport: viewport)
        }
        let point = try screenPoint(of: "Lonely", in: scene)
        #expect(abs(point.x - viewport.width / 2) < 1, "the selection was not centered")
        #expect(abs(point.y - viewport.height / 2) < 1)
        #expect(scene.camera.pivot != before.pivot)
    }

    @Test func aClickOnThePictureSelectsWithoutMovingTheCamera() throws {
        let scene = settledScene()
        var chosen: String??
        scene.onSelect = { chosen = .some($0) }
        let point = try screenPoint(of: "SpokeA", in: scene)
        scene.pointerDown(at: point, viewport: viewport, pans: false)
        scene.pointerUp(at: point, viewport: viewport, clickCount: 1)
        #expect(chosen == .some("SpokeA"))
        let pivot = scene.camera.pivot
        scene.setSelection("SpokeA")
        _ = scene.advance(now: 2000, viewport: viewport)
        // The reveal only fires for selections made elsewhere; this one came from the picture.
        #expect(scene.camera.pivot == pivot)
    }

    @Test func draggingASphereParksIt() throws {
        let scene = settledScene()
        let start = try screenPoint(of: "SpokeB", in: scene)
        // Whichever sphere is in front at that point is the one the reader would see and grab.
        let grabbed = try #require(scene.pick(at: start, viewport: viewport))
        scene.pointerDown(at: start, viewport: viewport, pans: false)
        let end = CGPoint(x: start.x + 120, y: start.y - 40)
        scene.pointerDragged(to: end, delta: CGSize(width: 120, height: -40), viewport: viewport)
        scene.pointerUp(at: end, viewport: viewport, clickCount: 1)
        #expect(scene.pinnedCount == 1)
        #expect(scene.sim.isPinned(grabbed))
        let landed = try screenPoint(of: grabbed, in: scene)
        #expect(abs(landed.x - end.x) < 1 && abs(landed.y - end.y) < 1, "the sphere did not follow the pointer")
        scene.releasePins()
        #expect(scene.pinnedCount == 0)
    }

    /// A small graph's spheres are drawn at their natural size rather than the enormous room the
    /// layout can afford them, so they do not cover each other in projection.
    @Test func spheresAreCappedAtTheirNaturalSize() {
        let scene = settledScene()
        var colors = palette()
        let frame = scene.frame(viewport: viewport, palette: &colors)
        let pointsPerUnit = scene.camera.pointsPerUnit(
            atDepth: scene.camera.distance, viewportHeight: Float(viewport.height))
        for node in frame.nodes {
            #expect(node.position.w * pointsPerUnit <= KnowledgeGraphScene.naturalRadiusPoints * 1.5 + 0.01)
        }
    }

    @Test func draggingEmptySpaceTurnsThePicture() {
        let scene = settledScene()
        let yaw = scene.camera.yaw
        scene.pointerDown(at: CGPoint(x: 3, y: 3), viewport: viewport, pans: false)
        scene.pointerDragged(to: CGPoint(x: 60, y: 3), delta: CGSize(width: 57, height: 0), viewport: viewport)
        scene.pointerUp(at: CGPoint(x: 60, y: 3), viewport: viewport, clickCount: 1)
        #expect(scene.camera.yaw != yaw)
        #expect(scene.hasInteracted)
        #expect(!scene.autoRotates, "the first touch stops the idle turn")
    }

    @Test func zoomingTowardAPointKeepsItUnderThePointer() throws {
        let scene = settledScene()
        let point = try screenPoint(of: "SpokeC", in: scene)
        let distance = scene.camera.distance
        scene.scroll(deltaX: 0, deltaY: 5, precise: false, zooms: false, at: point, viewport: viewport)
        #expect(scene.camera.distance < distance, "a wheel scroll up did not zoom in")
        let after = try screenPoint(of: "SpokeC", in: scene)
        // The anchor is exact on the pivot plane and close off it.
        #expect(abs(after.x - point.x) < 15 && abs(after.y - point.y) < 15, "\(point) drifted to \(after)")
    }
}

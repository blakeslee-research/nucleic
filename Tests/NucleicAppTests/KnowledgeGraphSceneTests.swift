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

    /// A scene with the sample adopted and settled, turning switched off so nothing moves under
    /// the assertions.
    private func settledScene() -> KnowledgeGraphScene {
        let scene = KnowledgeGraphScene()
        scene.autoRotates = false
        let snapshot = sample()
        scene.adopt(snapshot: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        var now: TimeInterval = 0
        for _ in 0..<(15 * 60) {
            now += 1.0 / 60
            _ = scene.advance(now: now, viewport: viewport)
        }
        return scene
    }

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

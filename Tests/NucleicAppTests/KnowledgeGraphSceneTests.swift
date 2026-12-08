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

    // MARK: - Group captions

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

    // MARK: - Camera

}

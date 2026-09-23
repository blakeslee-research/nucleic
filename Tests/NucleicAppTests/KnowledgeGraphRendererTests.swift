import AppKit
import CoreGraphics
import Foundation
import Metal
import NucleicCore
import Testing

@testable import NucleicApp

/// The Metal renderer, exercised offscreen: the shaders compile at launch from source, and this is
/// the only place that fact is checked before a window opens. Skips silently on a machine with no
/// GPU available to the process.
///
/// Set `NUCLEIC_KNOWLEDGE_GRAPH_SNAPSHOT_DIR` to a directory to also write the rendered frames out
/// as PNGs — the way to look at the picture without launching the app.
@Suite("Knowledge graph viewer — renderer")
@MainActor
struct KnowledgeGraphRendererTests {
    private let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    private let size = CGSize(width: 900, height: 600)

    /// A graph the size a real project reaches: one big component with cycles, a few small ones,
    /// and a loose remainder, in several types.
    private func large(_ count: Int = 200) -> KnowledgeGraphSnapshot {
        var nodes: [KnowledgeGraphSnapshot.Node] = []
        var edges: [KnowledgeGraphSnapshot.Edge] = []
        let types = ["component", "gotcha", "decision", "convention", "feature", "reference", ""]
        var degree = [Int](repeating: 0, count: count)
        func name(_ i: Int) -> String {
            ["Knowledge", "Hydrangea", "Composer", "Mesh", "Session", "Container"][i % 6]
                + ["Store", "Gate", "Router", "Ledger", "Policy", "Bridge", "Sweep"][(i * 5) % 7] + "\(i)"
        }
        func link(_ a: Int, _ b: Int, _ type: String) {
            edges.append(.init(from: name(a), to: name(b), type: type, createdAt: stamp, createdBySession: nil))
            degree[a] += 1
            degree[b] += 1
        }
        let connected = count * 3 / 4
        for i in 1..<connected {
            link(i / 2, i, "depends_on")
            if i % 5 == 0 { link(i, (i * 13) % connected, "uses") }
            if i % 3 == 0 { link((i * 7) % connected, i, "part_of") }
        }
        var base = connected
        while base + 5 < count {
            for k in 1..<6 { link(base, base + k, "related_to") }
            base += 6
        }
        for i in 0..<count {
            nodes.append(.init(
                name: name(i),
                type: types[i % types.count], createdAt: stamp, updatedAt: stamp,
                observationCount: 1 + (i * 7) % 12, anchorCount: i % 4 == 0 ? 1 : 0,
                relationCount: degree[i]))
        }
        return KnowledgeGraphSnapshot(
            nodes: nodes, edges: edges, totalEntities: count, totalRelations: edges.count,
            totalObservations: nodes.reduce(0) { $0 + $1.observationCount })
    }

    private func settledScene(_ snapshot: KnowledgeGraphSnapshot) -> KnowledgeGraphScene {
        let scene = KnowledgeGraphScene()
        scene.autoRotates = false
        scene.adopt(snapshot: snapshot, seed: KnowledgeGraphLayout.positions(for: snapshot))
        var now: TimeInterval = 0
        for _ in 0..<(12 * 60) {
            now += 1.0 / 60
            _ = scene.advance(now: now, viewport: size)
        }
        return scene
    }

    /// Pixels that are not the background, as a share of the image.
    private func coverage(of image: CGImage, background: SIMD4<Float>) -> Double {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        let bgr = (
            UInt8((background.z * 255).rounded()), UInt8((background.y * 255).rounded()),
            UInt8((background.x * 255).rounded()))
        var drawn = 0
        let total = image.width * image.height
        for pixel in 0..<total {
            let offset = pixel * 4
            let b = bytes[offset], g = bytes[offset + 1], r = bytes[offset + 2]
            if abs(Int(b) - Int(bgr.0)) > 6 || abs(Int(g) - Int(bgr.1)) > 6 || abs(Int(r) - Int(bgr.2)) > 6 {
                drawn += 1
            }
        }
        return Double(drawn) / Double(max(total, 1))
    }

    private func save(_ image: CGImage, as name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["NUCLEIC_KNOWLEDGE_GRAPH_SNAPSHOT_DIR"]
        else { return }
        let representation = NSBitmapImageRep(cgImage: image)
        let png = try #require(representation.representation(using: .png, properties: [:]))
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: url)
    }

    @Test func aDenseGraphRendersOffscreen() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let scene = settledScene(large())
        let renderer = try #require(KnowledgeGraphRenderer(scene: scene, device: device, scale: 2))
        #expect(scene.rendererFailure == nil)
        let appearance = try #require(NSAppearance(named: .darkAqua))
        var palette = KnowledgeGraphPalette(appearance: appearance)
        // The frame must carry the relations, or the picture below is a scatter of spheres and
        // proves nothing about the edge pass.
        let frame = scene.frame(viewport: size, palette: &palette)
        let drawable = scene.snapshot.edges.filter { $0.from != $0.to }.count
        #expect(frame.edges.count == drawable && drawable > 100)

        let plain = try #require(renderer.renderImage(size: size, scale: 2, appearance: appearance))
        #expect(plain.width == 1800 && plain.height == 1200)
        let drawn = coverage(of: plain, background: palette.background)
        #expect(drawn > 0.02, "only \(drawn * 100)% of the frame was drawn on")
        #expect(drawn < 0.9, "\(drawn * 100)% of the frame was drawn on — the picture is a wall")
        try save(plain, as: "dense-dark.png")

        // A selection: its neighborhood at full strength, the rest receding, edge types labelled.
        scene.setSelection(scene.snapshot.nodes[3].name)
        let focused = try #require(renderer.renderImage(size: size, scale: 2, appearance: appearance))
        #expect(coverage(of: focused, background: palette.background) > 0.01)
        try save(focused, as: "dense-dark-selected.png")

        // Light appearance, from another angle, zoomed in.
        renderer.invalidatePalette()
        let light = try #require(NSAppearance(named: .aqua))
        scene.setSelection(nil)
        scene.turn(yawSteps: 6, pitchSteps: -2)
        scene.zoom(by: 0.55)
        let zoomed = try #require(renderer.renderImage(size: size, scale: 2, appearance: light))
        let lightPalette = KnowledgeGraphPalette(appearance: light)
        #expect(coverage(of: zoomed, background: lightPalette.background) > 0.02)
        try save(zoomed, as: "dense-light-zoomed.png")
    }

    /// Hop focus is the one control that *removes* entities rather than dimming them, and the
    /// renderer is where that claim has to hold: a scene that kept the rest of the graph as
    /// invisible geometry would satisfy every count assertion elsewhere and still draw — and cost —
    /// the whole picture. Both images are made from the same camera, since `renderImage` does not
    /// advance the scene and the refit focus asked for has therefore not happened yet, which is
    /// what makes the comparison about what was drawn rather than about where the camera landed.
    @Test func hopFocusDrawsLessOfTheGraph() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let scene = settledScene(large())
        let renderer = try #require(KnowledgeGraphRenderer(scene: scene, device: device, scale: 2))
        let appearance = try #require(NSAppearance(named: .darkAqua))
        var palette = KnowledgeGraphPalette(appearance: appearance)
        let whole = try #require(renderer.renderImage(size: size, scale: 2, appearance: appearance))
        let everything = coverage(of: whole, background: palette.background)

        // Node 3 is wired into the spine of the fixture, so two hops is a real neighborhood and
        // not a lone bead — a focus that emptied the picture would pass the comparison below for
        // the wrong reason.
        scene.setSelection(scene.snapshot.nodes[3].name)
        scene.setHopLimit(2)
        let frame = scene.frame(viewport: size, palette: &palette)
        #expect(frame.nodes.count > 2 && frame.nodes.count < scene.snapshot.nodes.count,
                "\(frame.nodes.count) of \(scene.snapshot.nodes.count) entities left")
        #expect(scene.hiddenByFocus == scene.snapshot.nodes.count - frame.nodes.count)
        // An edge only survives with both of its ends, or the picture grows relations into nothing.
        #expect(frame.edges.count < scene.snapshot.edges.count)

        let near = try #require(renderer.renderImage(size: size, scale: 2, appearance: appearance))
        let neighborhood = coverage(of: near, background: palette.background)
        #expect(neighborhood > 0.001, "the focused frame is blank")
        #expect(neighborhood < everything,
                "\(neighborhood * 100)% drawn focused vs \(everything * 100)% for the whole graph")
        try save(near, as: "dense-dark-focused.png")
    }

    @Test func aSmallGraphRendersAtNaturalSize() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let scene = settledScene(large(14))
        let renderer = try #require(KnowledgeGraphRenderer(scene: scene, device: device, scale: 2))
        let appearance = try #require(NSAppearance(named: .darkAqua))
        let image = try #require(renderer.renderImage(size: size, scale: 2, appearance: appearance))
        let palette = KnowledgeGraphPalette(appearance: appearance)
        let drawn = coverage(of: image, background: palette.background)
        #expect(drawn > 0.005 && drawn < 0.5, "\(drawn * 100)% drawn")
        try save(image, as: "small-dark.png")
    }
}

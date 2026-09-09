import CoreGraphics
import Foundation
import Testing
import simd

@testable import NucleicApp

/// The orbit camera's math, which hit-testing, label placement and node dragging all lean on:
/// projecting a point and unprojecting it back has to round-trip, and fitting has to frame the
/// whole graph.
@Suite("Knowledge graph viewer — camera")
struct KnowledgeGraphCameraTests {
    private let viewport = CGSize(width: 900, height: 600)

    @Test func thePivotProjectsToTheMiddleOfTheFrame() {
        var camera = KnowledgeGraphCamera()
        camera.pivot = SIMD3(0.3, -0.2, 0.7)
        let (screen, depth) = camera.project(camera.pivot, viewport: viewport)
        #expect(abs(screen.x - 450) < 0.01)
        #expect(abs(screen.y - 300) < 0.01)
        #expect(abs(depth - camera.distance) < 1e-4)
    }

    /// Dragging a node moves it in the plane through it parallel to the screen, so unprojecting the
    /// pointer at the node's own depth has to land exactly on the node.
    @Test func projectAndUnprojectRoundTrip() {
        var camera = KnowledgeGraphCamera()
        camera.yaw = 1.1
        camera.pitch = -0.4
        camera.distance = 2.8
        for world in [SIMD3<Float>(0.4, 0.1, -0.3), SIMD3(-0.8, 0.6, 0.2), SIMD3(0, 0, 0)] {
            let (screen, depth) = camera.project(world, viewport: viewport)
            let back = camera.unproject(screen, depth: depth, viewport: viewport)
            #expect(simd_length(back - world) < 1e-4, "\(world) came back as \(back)")
        }
    }

    /// Screen-right is world-right and screen-up is world-up from the default angle, which is what
    /// makes a drag feel like it grabs the picture.
    @Test func screenAxesFollowTheCamerasRightAndUp() {
        var camera = KnowledgeGraphCamera()
        camera.yaw = 0
        camera.pitch = 0
        let origin = camera.project(SIMD3(0, 0, 0), viewport: viewport).screen
        let right = camera.project(SIMD3(0.2, 0, 0), viewport: viewport).screen
        let up = camera.project(SIMD3(0, 0.2, 0), viewport: viewport).screen
        #expect(right.x > origin.x)
        #expect(abs(right.y - origin.y) < 0.01)
        #expect(up.y < origin.y, "screen y grows downward, so world-up must project higher")
    }

    /// Fitting puts the whole ball inside the frame on the narrower axis, with a little margin.
    @Test func fittingDistanceFramesTheBall() {
        let radius: Float = 1.3
        let aspect = Float(viewport.width / viewport.height)
        var camera = KnowledgeGraphCamera()
        camera.distance = KnowledgeGraphCamera.fittingDistance(radius: radius, aspect: aspect)
        // The rim of the ball, straight up from the pivot as seen by the camera.
        let rim = camera.pivot + camera.up * radius
        let (screen, _) = camera.project(rim, viewport: viewport)
        #expect(screen.y > 0, "the top of the graph is off the frame")
        #expect(screen.y < 300 * 0.35, "the graph is framed too loosely")
    }

    @Test func easingConvergesAndReportsSettled() {
        var camera = KnowledgeGraphCamera()
        var target = camera
        target.pivot = SIMD3(1, 1, 1)
        target.distance = 5
        target.yaw = 2
        for _ in 0..<400 { camera = camera.eased(toward: target, rate: 0.1) }
        #expect(camera.isSettled(against: target))
    }

    @Test func boundsCoverEverySphere() {
        let bounds = KnowledgeGraphBounds.fitting(
            [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 0.5, 0)], radii: [0.1, 0.2, 0.05])
        for (center, radius) in zip([SIMD3<Float>(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 0.5, 0)], [Float(0.1), 0.2, 0.05]) {
            #expect(simd_length(center - bounds.center) + radius <= bounds.radius + 1e-5)
        }
    }

    @Test func boundsOfNothingAreSane() {
        let bounds = KnowledgeGraphBounds.fitting([], radii: [])
        #expect(bounds.radius > 0)
        #expect(bounds.center == SIMD3(0, 0, 0))
    }
}

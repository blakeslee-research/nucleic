import Foundation
import simd

/// The knowledge graph's point of view: an **orbit camera** — it looks at a pivot from a distance,
/// turned by a yaw around the vertical axis and a pitch above or below the horizon.
///
/// An orbit camera rather than a free-flying one because the thing being looked at is a graph that
/// fits in a ball, and every question a reader asks of it — *what is behind that cluster, what does
/// this hub connect to, how deep does that chain go* — is answered by turning the ball rather than
/// walking around inside it. Turning is also the strongest depth cue a flat screen can offer: two
/// nodes that overlap from one angle separate from the next, and the eye reads their depth from
/// how far they slide against each other. So the interaction budget goes on making that turn cheap
/// (drag anywhere) and on keeping it stable (pitch is clamped short of the poles, where a look-at
/// camera would flip).
///
/// Pure value math on `simd`, with no Metal in sight: the renderer asks it for matrices, and the
/// hit-testing and label placement ask it to project points, and both of those are testable without
/// a GPU.
struct KnowledgeGraphCamera: Equatable {
    /// What the camera looks at and turns around, in the layout's unit space.
    var pivot = SIMD3<Float>(0, 0, 0)
    /// Distance from the pivot to the eye. This is what zoom changes — a *dolly* rather than a
    /// change of field of view, so perspective stays constant and near things grow the way they
    /// would if the reader leaned in.
    var distance: Float = 3.5
    /// Turn around the vertical axis, radians. Started off-axis, so the very first frame already
    /// shows the graph in depth rather than square-on where a 3D layout looks like a flat one.
    var yaw: Float = 0.55
    /// Elevation above the horizon, radians, clamped short of ±90° (see ``pitchLimit``).
    var pitch: Float = 0.32

    /// Vertical field of view. Narrow enough that perspective doesn't distort the rim of the
    /// picture, wide enough that the graph fills the frame from a sensible distance.
    static let fovY: Float = 40 * .pi / 180
    /// The poles are excluded: with the eye straight above the pivot the "up" direction is
    /// undefined and a look-at camera rolls unpredictably.
    static let pitchLimit: Float = .pi / 2 - 0.04

    /// Unit vector from the pivot toward the eye.
    var orbitDirection: SIMD3<Float> {
        SIMD3(cos(pitch) * sin(yaw), sin(pitch), cos(pitch) * cos(yaw))
    }

    var position: SIMD3<Float> { pivot + orbitDirection * distance }

    /// The direction the camera looks along.
    var forward: SIMD3<Float> { -orbitDirection }

    /// Screen-right, in world space.
    var right: SIMD3<Float> {
        let r = simd_cross(forward, SIMD3<Float>(0, 1, 0))
        let length = simd_length(r)
        return length > 1e-6 ? r / length : SIMD3<Float>(1, 0, 0)
    }

    /// Screen-up, in world space.
    var up: SIMD3<Float> { simd_cross(right, forward) }

    // MARK: - Matrices

    /// World → view (eye at the origin, looking down −z).
    var viewMatrix: simd_float4x4 {
        let eye = position
        let f = forward, s = right, u = up
        return simd_float4x4(columns: (
            SIMD4(s.x, u.x, -f.x, 0),
            SIMD4(s.y, u.y, -f.y, 0),
            SIMD4(s.z, u.z, -f.z, 0),
            SIMD4(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)))
    }

    /// Near and far planes bracket the content rather than being fixed, so depth precision is
    /// spent where the nodes are whatever the zoom.
    func clipPlanes(contentRadius: Float) -> (near: Float, far: Float) {
        let reach = max(contentRadius, 0.1)
        let near = max(0.005, (distance - reach * 2) * 0.5)
        let far = distance + reach * 3 + 1
        return (near, max(far, near + 0.1))
    }

    /// View → clip, Metal conventions (NDC z in 0…1).
    func projectionMatrix(aspect: Float, contentRadius: Float) -> simd_float4x4 {
        let (near, far) = clipPlanes(contentRadius: contentRadius)
        let ys = 1 / tan(Self.fovY / 2)
        let xs = ys / max(aspect, 1e-4)
        let zs = far / (near - far)
        return simd_float4x4(columns: (
            SIMD4(xs, 0, 0, 0),
            SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, zs, -1),
            SIMD4(0, 0, near * zs, 0)))
    }

    // MARK: - Projection helpers (CPU side)

    /// How many screen points one world unit spans at `depth` in front of the eye.
    func pointsPerUnit(atDepth depth: Float, viewportHeight: Float) -> Float {
        viewportHeight / 2 / (max(depth, 1e-4) * tan(Self.fovY / 2))
    }

    /// A world point on screen: where it lands (top-left origin, points) and how far in front of
    /// the eye it is. `depth <= 0` means it is behind the camera and `screen` is meaningless.
    func project(_ world: SIMD3<Float>, viewport: CGSize) -> (screen: CGPoint, depth: Float) {
        let rel = world - position
        let depth = simd_dot(rel, forward)
        let x = simd_dot(rel, right), y = simd_dot(rel, up)
        let scale = pointsPerUnit(atDepth: depth, viewportHeight: Float(viewport.height))
        return (
            CGPoint(
                x: CGFloat(Float(viewport.width) / 2 + x * scale),
                y: CGFloat(Float(viewport.height) / 2 - y * scale)),
            depth)
    }

    /// The world point under a screen location at `depth` in front of the eye — the inverse of
    /// ``project(_:viewport:)`` on the plane parallel to the screen at that depth.
    func unproject(_ screen: CGPoint, depth: Float, viewport: CGSize) -> SIMD3<Float> {
        let scale = pointsPerUnit(atDepth: depth, viewportHeight: Float(viewport.height))
        let x = (Float(screen.x) - Float(viewport.width) / 2) / scale
        let y = (Float(viewport.height) / 2 - Float(screen.y)) / scale
        return position + forward * depth + right * x + up * y
    }

    // MARK: - Framing

    /// The distance from which a ball of `radius` around the pivot just fills the frame, with a
    /// little margin for the outermost node's own sphere and its label.
    static func fittingDistance(radius: Float, aspect: Float) -> Float {
        let halfVertical = fovY / 2
        let halfHorizontal = atan(tan(halfVertical) * max(aspect, 1e-4))
        let half = min(halfVertical, halfHorizontal)
        return max(radius, 0.1) / sin(half) * 1.06
    }

    /// A step toward `target` — fast enough to keep up with a settling layout, slow enough that a
    /// reframing reads as a camera move rather than a jump. `rate` is the share of the remaining
    /// gap closed this step (a function of the frame time, so the ease is the same speed at any
    /// refresh rate).
    func eased(toward target: KnowledgeGraphCamera, rate: Float) -> KnowledgeGraphCamera {
        var result = self
        result.pivot += (target.pivot - pivot) * rate
        result.distance += (target.distance - distance) * rate
        result.yaw += (target.yaw - yaw) * rate
        result.pitch += (target.pitch - pitch) * rate
        return result
    }

    /// True when `self` and `other` are close enough that easing between them would not move a pixel.
    func isSettled(against other: KnowledgeGraphCamera) -> Bool {
        simd_length(pivot - other.pivot) < 1e-4 * max(distance, 1)
            && abs(distance - other.distance) < 1e-4 * max(distance, 1)
            && abs(yaw - other.yaw) < 1e-4 && abs(pitch - other.pitch) < 1e-4
    }
}

/// The smallest ball around a set of node spheres — what the camera frames.
struct KnowledgeGraphBounds: Equatable {
    var center = SIMD3<Float>(0, 0, 0)
    var radius: Float = 1

    static func fitting(_ centers: [SIMD3<Float>], radii: [Float]) -> KnowledgeGraphBounds {
        guard !centers.isEmpty else { return KnowledgeGraphBounds() }
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var high = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for (i, c) in centers.enumerated() {
            let r = i < radii.count ? radii[i] : 0
            low = simd_min(low, c - r)
            high = simd_max(high, c + r)
        }
        let center = (low + high) / 2
        var radius: Float = 0
        for (i, c) in centers.enumerated() {
            let r = i < radii.count ? radii[i] : 0
            radius = max(radius, simd_length(c - center) + r)
        }
        // Floored, so a single node or a coincident pair doesn't ask for infinite magnification.
        return KnowledgeGraphBounds(center: center, radius: max(radius, 0.25))
    }
}

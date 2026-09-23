import AppKit
import Metal
import MetalKit
import NucleicCore
import QuartzCore
import os
import simd

private let logger = Logger(subsystem: "com.nucleic", category: "knowledge-graph-renderer")

/// Draws a ``KnowledgeGraphFrame`` with Metal: sphere impostors for the nodes, screen-space ribbons
/// with arrowheads for the relations, and atlas-textured quads for the labels — three instanced
/// draw calls per frame, however big the graph.
///
/// **Why the GPU.** The plane canvas this replaced drew a few hundred badges through a SwiftUI
/// `Canvas` and was already spending its frame budget at rest. A picture the reader *turns* is
/// redrawn continuously while they hold it, and a turn is exactly the interaction that has to feel
/// weightless for the third dimension to read at all. Instanced Metal drawing makes the redraw
/// cost independent of the node count for any graph the snapshot cap allows, and leaves the CPU
/// for the physics.
///
/// **Sphere impostors** rather than sphere meshes: each node is one screen-aligned quad whose
/// fragment shader shades it as a lit sphere and discards the corners. The silhouette is a perfect
/// circle at any zoom, the lighting gives every node the same depth cue for free, and there is no
/// mesh to store. The layout guarantees no two spheres interpenetrate, so the quad's single depth
/// is enough — the case where impostors and meshes differ never arises.
///
/// **Shaders compile at launch** from the source below rather than from a `.metal` file in the
/// package. SwiftPM would compile that file with the Metal toolchain, which Xcode no longer ships
/// by default — a build machine without the optional download would fail to build the whole app.
/// Compiling from source costs a few tens of milliseconds the first time this window opens and
/// needs nothing but the Metal framework that is always present.
@MainActor
final class KnowledgeGraphRenderer: NSObject {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let nodePipeline: MTLRenderPipelineState
    private let edgePipeline: MTLRenderPipelineState
    private let labelPipeline: MTLRenderPipelineState
    private let depthWriting: MTLDepthStencilState
    private let depthReading: MTLDepthStencilState
    private let depthIgnoring: MTLDepthStencilState
    private let atlas: KnowledgeGraphLabelAtlas
    private let scene: KnowledgeGraphScene

    /// Three frames may be in flight: the CPU writes instance data for frame N+2 while the GPU
    /// reads frames N and N+1, and never touches a buffer the GPU is still reading.
    private static let framesInFlight = 3
    private let inFlight = DispatchSemaphore(value: KnowledgeGraphRenderer.framesInFlight)
    private var slots: [FrameBuffers]
    private var frameIndex = 0
    private var palette: KnowledgeGraphPalette?

    static let sampleCount = 4
    static let colorFormat = MTLPixelFormat.bgra8Unorm
    static let depthFormat = MTLPixelFormat.depth32Float

    /// GPU-side layouts, mirrored by the `struct`s in ``shaderSource``.
    private struct Uniforms {
        var projection: simd_float4x4
        var view: simd_float4x4
        /// x, y = drawable size in pixels; z = pixels per unit at depth 1; w = pixels per point.
        var viewport: SIMD4<Float>
        /// x = fog start depth, y = fog end depth, z = fog strength.
        var fog: SIMD4<Float>
        var background: SIMD4<Float>
        /// xyz = direction toward the light, in view space.
        var light: SIMD4<Float>
    }

    private struct LabelInstance {
        /// x, y, width, height in pixels, top-left origin.
        var rect: SIMD4<Float>
        var uv: SIMD4<Float>
        /// rgb + alpha of the text.
        var color: SIMD4<Float>
        /// rgb + alpha of the plate behind it.
        var plate: SIMD4<Float>
    }

    private struct FrameBuffers {
        var uniforms: MTLBuffer
        var nodes: MTLBuffer?
        var edges: MTLBuffer?
        var labels: MTLBuffer?
    }

    init?(scene: KnowledgeGraphScene, device: MTLDevice, scale: CGFloat) {
        self.scene = scene
        self.device = device
        guard let queue = device.makeCommandQueue() else {
            scene.rendererFailure = "Couldn't create a Metal command queue."
            return nil
        }
        self.queue = queue
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            logger.error("knowledge graph shaders failed to compile: \(error.localizedDescription, privacy: .public)")
            scene.rendererFailure = "The graph's shaders didn't compile on this Mac.\n\(error.localizedDescription)"
            return nil
        }
        func pipeline(_ vertex: String, _ fragment: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = vertex
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.rasterSampleCount = Self.sampleCount
            descriptor.depthAttachmentPixelFormat = Self.depthFormat
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = Self.colorFormat
            color.isBlendingEnabled = true
            color.rgbBlendOperation = .add
            color.alphaBlendOperation = .add
            color.sourceRGBBlendFactor = .sourceAlpha
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        do {
            nodePipeline = try pipeline("nodeVertex", "nodeFragment")
            edgePipeline = try pipeline("edgeVertex", "edgeFragment")
            labelPipeline = try pipeline("labelVertex", "labelFragment")
        } catch {
            logger.error("knowledge graph pipelines failed: \(error.localizedDescription, privacy: .public)")
            scene.rendererFailure = "Couldn't build the graph's render pipelines.\n\(error.localizedDescription)"
            return nil
        }
        func depthState(compare: MTLCompareFunction, writes: Bool) -> MTLDepthStencilState? {
            let descriptor = MTLDepthStencilDescriptor()
            descriptor.depthCompareFunction = compare
            descriptor.isDepthWriteEnabled = writes
            return device.makeDepthStencilState(descriptor: descriptor)
        }
        guard let writing = depthState(compare: .less, writes: true),
            let reading = depthState(compare: .lessEqual, writes: false),
            let ignoring = depthState(compare: .always, writes: false),
            let atlas = KnowledgeGraphLabelAtlas(device: device, scale: scale)
        else {
            scene.rendererFailure = "Couldn't allocate the graph's GPU resources."
            return nil
        }
        depthWriting = writing
        depthReading = reading
        depthIgnoring = ignoring
        self.atlas = atlas
        var slots: [FrameBuffers] = []
        for _ in 0..<Self.framesInFlight {
            guard let uniforms = device.makeBuffer(
                length: MemoryLayout<Uniforms>.stride, options: .storageModeShared)
            else {
                scene.rendererFailure = "Couldn't allocate the graph's GPU resources."
                return nil
            }
            slots.append(FrameBuffers(uniforms: uniforms))
        }
        self.slots = slots
        super.init()
    }

    /// The window's appearance changed, or this is the first frame: re-resolve every color.
    func invalidatePalette() {
        palette = nil
    }

    func setScale(_ scale: CGFloat) {
        atlas.setScale(scale)
    }

    // MARK: - Drawing

    /// One frame. Advances the picture, asks the scene what to draw, and encodes it. Returns
    /// whether the picture is still animating, so the view can decide between continuous redraws
    /// and drawing on demand.
    func draw(in view: MTKView, appearance: NSAppearance) -> Bool {
        let viewport = view.bounds.size
        guard viewport.width > 1, viewport.height > 1 else { return false }
        let animating = scene.advance(now: CACurrentMediaTime(), viewport: viewport)

        var palette = self.palette ?? KnowledgeGraphPalette(appearance: appearance)
        let frame = scene.frame(viewport: viewport, palette: &palette)
        self.palette = palette
        view.clearColor = MTLClearColor(
            red: Double(palette.background.x), green: Double(palette.background.y),
            blue: Double(palette.background.z), alpha: 1)

        guard let descriptor = view.currentRenderPassDescriptor,
            let drawable = view.currentDrawable
        else { return animating }
        guard let commandBuffer = encode(
            frame, into: descriptor, drawableSize: view.drawableSize, palette: palette)
        else { return animating }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return animating
    }

    /// The picture as an image, rendered offscreen at `size` points — the renderer's own test
    /// seam, and what a snapshot of the graph would be made from. Blocks until the GPU is done.
    func renderImage(size: CGSize, scale: CGFloat, appearance: NSAppearance) -> CGImage? {
        atlas.setScale(scale)
        var palette = self.palette ?? KnowledgeGraphPalette(appearance: appearance)
        let frame = scene.frame(viewport: size, palette: &palette)
        self.palette = palette
        let width = Int(size.width * scale), height = Int(size.height * scale)
        guard width > 0, height > 0 else { return nil }

        func multisampled(_ format: MTLPixelFormat) -> MTLTextureDescriptor {
            let descriptor = MTLTextureDescriptor()
            descriptor.textureType = .type2DMultisample
            descriptor.pixelFormat = format
            descriptor.width = width
            descriptor.height = height
            descriptor.sampleCount = Self.sampleCount
            descriptor.usage = .renderTarget
            descriptor.storageMode = .private
            return descriptor
        }
        let color = multisampled(Self.colorFormat)
        let depth = multisampled(Self.depthFormat)
        let resolved = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.colorFormat, width: width, height: height, mipmapped: false)
        resolved.usage = .renderTarget
        resolved.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let colorTexture = device.makeTexture(descriptor: color),
            let depthTexture = device.makeTexture(descriptor: depth),
            let resolvedTexture = device.makeTexture(descriptor: resolved)
        else { return nil }

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = colorTexture
        descriptor.colorAttachments[0].resolveTexture = resolvedTexture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .multisampleResolve
        descriptor.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(palette.background.x), green: Double(palette.background.y),
            blue: Double(palette.background.z), alpha: 1)
        descriptor.depthAttachment.texture = depthTexture
        descriptor.depthAttachment.loadAction = .clear
        descriptor.depthAttachment.storeAction = .dontCare
        descriptor.depthAttachment.clearDepth = 1

        guard let commandBuffer = encode(
            frame, into: descriptor, drawableSize: CGSize(width: width, height: height), palette: palette)
        else { return nil }
        if resolvedTexture.storageMode == .managed, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.synchronize(resource: resolvedTexture)
            blit.endEncoding()
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            resolvedTexture.getBytes(
                base, bytesPerRow: bytesPerRow,
                from: MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0), size: MTLSize(width: width, height: height, depth: 1)),
                mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Encode one frame into `descriptor`: three instanced draws. The returned command buffer is
    /// not yet committed, so the caller can present a drawable or wait on it.
    private func encode(
        _ frame: KnowledgeGraphFrame, into descriptor: MTLRenderPassDescriptor,
        drawableSize: CGSize, palette: KnowledgeGraphPalette
    ) -> MTLCommandBuffer? {
        let scale = Float(atlas.scale)
        let labels = labelInstances(for: frame, palette: palette, scale: scale)

        inFlight.wait()
        let slotIndex = frameIndex % Self.framesInFlight
        frameIndex += 1
        var slot = slots[slotIndex]

        var uniforms = Uniforms(
            projection: frame.projection,
            view: frame.view,
            viewport: SIMD4(
                Float(drawableSize.width), Float(drawableSize.height),
                Float(drawableSize.height) / 2 / tan(KnowledgeGraphCamera.fovY / 2), scale),
            fog: SIMD4(frame.fogNear, frame.fogFar, 0.62, 0),
            background: palette.background,
            light: SIMD4(simd_normalize(SIMD3<Float>(-0.35, 0.55, 0.75)), 0))
        slot.uniforms.contents().copyMemory(from: &uniforms, byteCount: MemoryLayout<Uniforms>.stride)
        slot.nodes = upload(frame.nodes, into: slot.nodes)
        slot.edges = upload(frame.edges, into: slot.edges)
        slot.labels = upload(labels, into: slot.labels)
        slots[slotIndex] = slot

        guard let commandBuffer = queue.makeCommandBuffer() else {
            inFlight.signal()
            return nil
        }
        let semaphore = inFlight
        commandBuffer.addCompletedHandler { _ in semaphore.signal() }
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            commandBuffer.commit()
            return nil
        }
        encoder.label = "knowledge graph"
        encoder.setVertexBuffer(slot.uniforms, offset: 0, index: 1)
        encoder.setFragmentBuffer(slot.uniforms, offset: 0, index: 1)

        if let nodes = slot.nodes, !frame.nodes.isEmpty {
            encoder.setRenderPipelineState(nodePipeline)
            encoder.setDepthStencilState(depthWriting)
            encoder.setVertexBuffer(nodes, offset: 0, index: 0)
            encoder.drawPrimitives(
                type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: frame.nodes.count)
        }
        if let edges = slot.edges, !frame.edges.isEmpty {
            encoder.setRenderPipelineState(edgePipeline)
            encoder.setDepthStencilState(depthReading)
            encoder.setVertexBuffer(edges, offset: 0, index: 0)
            encoder.drawPrimitives(
                type: .triangle, vertexStart: 0, vertexCount: 9, instanceCount: frame.edges.count)
        }
        if let labelBuffer = slot.labels, !labels.isEmpty {
            encoder.setRenderPipelineState(labelPipeline)
            encoder.setDepthStencilState(depthIgnoring)
            encoder.setVertexBuffer(labelBuffer, offset: 0, index: 0)
            encoder.setFragmentTexture(atlas.texture, index: 0)
            encoder.drawPrimitives(
                type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: labels.count)
        }
        encoder.endEncoding()
        return commandBuffer
    }

    /// Copy `items` into a shared buffer, reusing `existing` when it is big enough. Buffers only
    /// ever grow, and by half again, so a settling graph doesn't reallocate every frame.
    private func upload<T>(_ items: [T], into existing: MTLBuffer?) -> MTLBuffer? {
        guard !items.isEmpty else { return existing }
        let bytes = items.count * MemoryLayout<T>.stride
        var buffer = existing
        if buffer == nil || buffer!.length < bytes {
            buffer = device.makeBuffer(length: max(bytes, bytes * 3 / 2), options: .storageModeShared)
        }
        guard let buffer else { return nil }
        items.withUnsafeBytes { source in
            guard let base = source.baseAddress else { return }
            buffer.contents().copyMemory(from: base, byteCount: bytes)
        }
        return buffer
    }

    /// Resolve the frame's labels against the atlas. If the atlas fills mid-frame it is cleared
    /// and the pass restarts, so every label drawn this frame is backed by a live entry.
    private func labelInstances(
        for frame: KnowledgeGraphFrame, palette: KnowledgeGraphPalette, scale: Float
    ) -> [LabelInstance] {
        var attempts = 0
        while attempts < 2 {
            attempts += 1
            var instances: [LabelInstance] = []
            instances.reserveCapacity(frame.labels.count)
            var full = false
            for label in frame.labels {
                guard let entry = atlas.entry(for: label.text, style: label.style) else {
                    full = true
                    break
                }
                let width = Float(entry.size.width), height = Float(entry.size.height)
                let x: Float, y: Float
                switch label.placement {
                case .below:
                    x = Float(label.anchor.x) - width / 2
                    y = Float(label.anchor.y)
                case .centered:
                    x = Float(label.anchor.x) - width / 2
                    y = Float(label.anchor.y) - height / 2
                }
                instances.append(LabelInstance(
                    rect: SIMD4(x * scale, y * scale, width * scale, height * scale),
                    uv: entry.uv,
                    color: SIMD4(label.color.x, label.color.y, label.color.z, label.alpha),
                    plate: SIMD4(palette.plate.x, palette.plate.y, palette.plate.z, 0.85 * label.alpha)))
            }
            if !full { return instances }
            atlas.clear()
        }
        return []
    }

    // MARK: - Shaders

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float4x4 projection;
        float4x4 view;
        float4 viewport;   // x,y = drawable size px; z = px per unit at depth 1; w = px per point
        float4 fog;        // x = start depth, y = end depth, z = strength
        float4 background;
        float4 light;      // xyz = toward the light, view space
    };

    struct NodeInstance { float4 position; float4 color; float4 ring; };
    struct EdgeInstance { float4 tail; float4 head; float4 color; float4 params; };
    struct LabelInstance { float4 rect; float4 uv; float4 color; float4 plate; };

    constant float2 quadCorners[6] = {
        float2(-1, -1), float2(1, -1), float2(1, 1),
        float2(-1, -1), float2(1, 1), float2(-1, 1)
    };

    static float fogFactor(float depth, constant Uniforms& u) {
        float t = saturate((depth - u.fog.x) / max(u.fog.y - u.fog.x, 1e-4));
        return t * t * (3.0 - 2.0 * t) * u.fog.z;
    }

    // MARK: Nodes — sphere impostors

    // How much light a bead's own colour swallows per radius of glass, for the Beer-Lambert term
    // below. Tuned so a mid-saturation tint is noticeably deeper through the middle than at the
    // rim without the middle going to mud.
    constant float kBeadAbsorption = 0.85;
    // The mean chord across a sphere's disc, in radii — ∫2√(1−r²) over the unit disc, ÷ its area.
    // Absorption is measured from *here* rather than from zero, so the middle of a bead is darker
    // than its colour and the edge is lighter, instead of the whole bead being darker than the
    // colour it was handed. That matters beyond taste: the type colour is one of the picture's
    // channels and the palette resolves the untyped bucket to the same mid grey the list rows
    // show, so a material that quietly took every tint two stops down would be answering the
    // "what type is this" question wrong.
    constant float kBeadMeanChord = 4.0 / 3.0;

    struct NodeVaryings {
        float4 position [[position]];
        float2 uv;
        float3 color;
        float4 ring;
        float radiusPx;
        float fog;
        /// How much of the glass this bead gets: 1 in focus, less as it recedes. Not opacity —
        /// see `KnowledgeGraphFrame.Node.color`.
        float emphasis;
    };

    vertex NodeVaryings nodeVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                   constant NodeInstance* nodes [[buffer(0)]],
                                   constant Uniforms& u [[buffer(1)]]) {
        NodeInstance n = nodes[iid];
        float4 center = u.view * float4(n.position.xyz, 1.0);
        float depth = -center.z;
        float pxPerUnit = u.viewport.z / max(depth, 1e-4);
        float radius = n.position.w;
        float radiusPx = radius * pxPerUnit;
        // A node perspective has shrunk to a speck is still drawn as a dot: a few pixels, so a
        // far cluster reads as a cluster rather than as noise.
        float minPx = 2.5 * u.viewport.w;
        if (radiusPx < minPx) { radius = minPx / pxPerUnit; radiusPx = minPx; }
        // A hair larger than the sphere, so the anti-aliased rim has room to fade out.
        float grow = 1.0 + 1.5 * u.viewport.w / max(radiusPx, 1.0);
        float2 corner = quadCorners[vid];
        float4 viewPosition = center + float4(corner * radius * grow, 0.0, 0.0);
        NodeVaryings out;
        out.position = u.projection * viewPosition;
        out.uv = corner * grow;
        out.color = n.color.rgb;
        out.ring = n.ring;
        out.radiusPx = radiusPx;
        out.fog = fogFactor(depth, u);
        out.emphasis = n.color.a;
        return out;
    }

    /// A bead of coloured glass, entirely analytic — no texture read, no framebuffer read, so the
    /// interior stays opaque and the spheres still never need sorting against each other.
    ///
    /// An impostor is the ideal shape for this: it knows its own normal exactly, and for a sphere
    /// it also knows the *chord* a view ray cuts, which is what turns Beer-Lambert absorption — the
    /// term that actually makes glass look like glass rather than like plastic — into one `exp()`
    /// instead of a ray march.
    ///
    /// The Fresnel rim is a readability channel, not decoration. At the zoom where a few hundred
    /// beads overlap, that bright edge is the only thing separating one silhouette from the next;
    /// without it, spheres of a similar tint merge into a single mass, which is the failure this
    /// material exists to fix. It is pushed away from the background rather than toward white, so
    /// it reads as an outline on a light window as well as a dark one.
    fragment float4 nodeFragment(NodeVaryings in [[stage_in]], constant Uniforms& u [[buffer(1)]]) {
        float d2 = dot(in.uv, in.uv);
        float d = sqrt(d2);
        float aa = u.viewport.w / max(in.radiusPx, 1.0);
        float coverage = 1.0 - smoothstep(1.0 - aa, 1.0 + aa, d);
        if (coverage <= 0.003) discard_fragment();

        float3 tint = in.color;
        float3 rim = mix(tint, saturate(1.0 - u.background.rgb), 0.55);
        float3 lit;

        if (in.radiusPx < 4.0 * u.viewport.w) {
            // Too small to shade. A one-pixel highlight is aliasing sparkle, not glass, and at the
            // zoom where the whole graph is on screen most beads are here. Absorption measured
            // from the mean chord cancels at the mean chord, so the flat colour is just the tint,
            // plus a hint of rim to keep the dot from disappearing into the background.
            lit = mix(tint, rim, 0.22);
        } else {
            float3 N = float3(in.uv, sqrt(saturate(1.0 - d2)));
            float3 V = float3(0.0, 0.0, 1.0);   // the impostor faces the eye, so N.z is N·V
            float3 L = normalize(u.light.xyz);
            float emphasis = saturate(in.emphasis);

            // Absorption over the glass this ray actually crosses — 2·N.z radii of it, thick
            // through the middle and thin at the rim, relative to the average bead. Pale and
            // washed at the edge, deep and rich in the centre: the gradient a bead has and a
            // Lambert ball does not, and on a saturated tint it is the channel the tint has
            // most room in that swings furthest.
            float3 transmitted = tint
                * exp(-(1.0 - tint) * kBeadAbsorption * (2.0 * N.z - kBeadMeanChord));
            // Sky above, ground below, in view space, rather than one headlight term — so a bead
            // is lit by the room it sits in and its top and bottom are told apart at a glance.
            lit = transmitted * mix(0.66, 1.12, 0.5 + 0.5 * N.y);

            // The focus the bead makes of the light on its own far wall, seen back through the
            // glass. On a sphere it sits opposite the surface highlight and a little in from the
            // rim; the refracted view ray says how much glass this pixel looks through, which is
            // what fades the spot out toward the edge where there is barely any.
            float3 refracted = refract(-V, N, 1.0 / 1.48);
            float2 spot = in.uv + normalize(L.xy + 1e-5) * 0.52;
            lit += rim * exp(-26.0 * dot(spot, spot)) * saturate(-refracted.z) * 0.5 * emphasis;

            // A tight reflection off the front surface, and Schlick's grazing-angle rim — which on
            // a sphere is exactly its silhouette.
            lit += pow(saturate(dot(N, normalize(L + V))), 64.0) * 0.55 * emphasis;
            float fresnel = 0.04 + 0.96 * pow(1.0 - saturate(N.z), 5.0);
            lit = mix(lit, rim, saturate(fresnel * emphasis));
        }

        if (in.ring.w > 0.0) {
            float ringWidth = min(in.ring.w * u.viewport.w / max(in.radiusPx, 1.0), 0.38);
            float inner = 1.0 - ringWidth;
            lit = mix(lit, in.ring.rgb, smoothstep(inner - aa, inner + aa, d));
        }
        lit = mix(lit, u.background.rgb, in.fog);
        return float4(lit, coverage);
    }

    // MARK: Edges — screen-space ribbons with an arrowhead

    struct EdgeVaryings {
        float4 position [[position]];
        float4 color;
    };

    static EdgeVaryings hidden() {
        EdgeVaryings out;
        out.position = float4(0.0, 0.0, 2.0, 1.0);   // outside the clip volume
        out.color = float4(0.0);
        return out;
    }

    vertex EdgeVaryings edgeVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                   constant EdgeInstance* edges [[buffer(0)]],
                                   constant Uniforms& u [[buffer(1)]]) {
        EdgeInstance e = edges[iid];
        float4 tailView = u.view * float4(e.tail.xyz, 1.0);
        float4 headView = u.view * float4(e.head.xyz, 1.0);
        float tailDepth = -tailView.z;
        float headDepth = -headView.z;
        float4 tailClip = u.projection * tailView;
        float4 headClip = u.projection * headView;
        if (tailClip.w <= 0.001 || headClip.w <= 0.001) return hidden();

        float2 halfExtent = u.viewport.xy * 0.5;
        float2 tailPx = tailClip.xy / tailClip.w * halfExtent;
        float2 headPx = headClip.xy / headClip.w * halfExtent;
        float2 span = headPx - tailPx;
        float length_ = length(span);
        if (length_ < 1e-3) return hidden();
        float2 dir = span / length_;
        float2 normal = float2(-dir.y, dir.x);

        // Stop at each sphere's rim rather than under it, so the arrowhead is visible.
        float gap = 2.0 * u.viewport.w;
        float start = e.tail.w * u.viewport.z / max(tailDepth, 1e-4) + gap;
        float end = length_ - e.head.w * u.viewport.z / max(headDepth, 1e-4) - gap;
        float arrow = e.params.y * u.viewport.w;
        float width = e.params.x * u.viewport.w;
        // Two spheres closer than their own rims: the line would run backwards, so skip it.
        if (end - start < arrow * 0.6) return hidden();
        float bodyEnd = max(end - arrow, start);
        float wing = arrow * 0.42;

        float along;
        float side;
        switch (vid) {
            case 0: along = start;   side =  width * 0.5; break;
            case 1: along = start;   side = -width * 0.5; break;
            case 2: along = bodyEnd; side = -width * 0.5; break;
            case 3: along = start;   side =  width * 0.5; break;
            case 4: along = bodyEnd; side = -width * 0.5; break;
            case 5: along = bodyEnd; side =  width * 0.5; break;
            case 6: along = end;     side = 0.0;          break;
            case 7: along = bodyEnd; side =  wing;        break;
            default: along = bodyEnd; side = -wing;       break;
        }
        float t = along / length_;
        float2 px = tailPx + dir * along + normal * side;
        // Depth and perspective interpolate linearly in screen space in 1/w and z/w, so a point
        // a fraction t along the *projected* segment gets a depth that agrees with the spheres.
        float ndcZ = mix(tailClip.z / tailClip.w, headClip.z / headClip.w, t);
        EdgeVaryings out;
        out.position = float4(px / halfExtent, ndcZ, 1.0);
        float fog = mix(fogFactor(tailDepth, u), fogFactor(headDepth, u), t);
        // Brighter toward the head — the second cue to direction after the arrowhead.
        float alpha = e.color.a * mix(e.params.z, 1.0, t) * (1.0 - 0.45 * fog);
        out.color = float4(mix(e.color.rgb, u.background.rgb, fog), alpha);
        return out;
    }

    fragment float4 edgeFragment(EdgeVaryings in [[stage_in]]) {
        return in.color;
    }

    // MARK: Labels — screen-space quads over the text atlas

    struct LabelVaryings {
        float4 position [[position]];
        float2 uv;
        float2 local;
        float2 size;
        float4 color;
        float4 plate;
    };

    vertex LabelVaryings labelVertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                     constant LabelInstance* labels [[buffer(0)]],
                                     constant Uniforms& u [[buffer(1)]]) {
        LabelInstance l = labels[iid];
        float2 c = (quadCorners[vid] + 1.0) * 0.5;
        float2 px = l.rect.xy + c * l.rect.zw;
        LabelVaryings out;
        out.position = float4(px.x / u.viewport.x * 2.0 - 1.0, 1.0 - px.y / u.viewport.y * 2.0, 0.0, 1.0);
        out.uv = float2(mix(l.uv.x, l.uv.z, c.x), mix(l.uv.y, l.uv.w, c.y));
        out.local = c * l.rect.zw;
        out.size = l.rect.zw;
        out.color = l.color;
        out.plate = l.plate;
        return out;
    }

    fragment float4 labelFragment(LabelVaryings in [[stage_in]],
                                  texture2d<float> atlas [[texture(0)]],
                                  constant Uniforms& u [[buffer(1)]]) {
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        float coverage = atlas.sample(linear, in.uv).r;
        // A rounded plate behind the text, so two captions that overlap stay legible instead of
        // interleaving into mush.
        float radius = 3.0 * u.viewport.w;
        float2 halfSize = in.size * 0.5;
        float2 q = abs(in.local - halfSize) - (halfSize - radius);
        float distance = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
        float plateCoverage = 1.0 - smoothstep(-0.7, 0.7, distance);
        float plateAlpha = in.plate.a * plateCoverage;
        float textAlpha = coverage * in.color.a;
        float outAlpha = textAlpha + plateAlpha * (1.0 - textAlpha);
        if (outAlpha <= 0.003) discard_fragment();
        float3 rgb = (in.color.rgb * textAlpha + in.plate.rgb * plateAlpha * (1.0 - textAlpha)) / outAlpha;
        return float4(rgb, outAlpha);
    }
    """
}

// MARK: - The view

/// The `MTKView` the graph is drawn into, and the one place its pointer, scroll, pinch and key
/// events are read. Being the hit view, it receives `scrollWheel` and `magnify` directly — no
/// event monitor needed, unlike a SwiftUI canvas — and hands each one to the scene as a gesture
/// with a meaning (orbit, pan, dolly, drag this node) rather than as raw deltas.
///
/// Flipped, so the points it reports have a top-left origin like the scene's projection.
final class KnowledgeGraphMetalView: MTKView {
    let scene: KnowledgeGraphScene
    private var renderer: KnowledgeGraphRenderer?
    private var trackingArea: NSTrackingArea?
    private var lastDragPoint: CGPoint?

    init(scene: KnowledgeGraphScene) {
        self.scene = scene
        let device = MTLCreateSystemDefaultDevice()
        super.init(frame: .zero, device: device)
        colorPixelFormat = KnowledgeGraphRenderer.colorFormat
        depthStencilPixelFormat = KnowledgeGraphRenderer.depthFormat
        sampleCount = KnowledgeGraphRenderer.sampleCount
        clearDepth = 1
        preferredFramesPerSecond = 60
        // On demand until something moves; the draw loop switches to continuous while it does.
        enableSetNeedsDisplay = true
        isPaused = true
        layer?.isOpaque = true
        if let device {
            renderer = KnowledgeGraphRenderer(scene: scene, device: device, scale: 2)
        } else {
            scene.rendererFailure = "This Mac has no Metal-capable GPU available to the app."
        }
        scene.onChange = { [weak self] in self?.needsDisplay = true }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let renderer else { return }
        let animating = renderer.draw(in: self, appearance: effectiveAppearance)
        // Continuous while the layout settles or the camera moves; otherwise redraw only when
        // asked, so an idle window costs nothing.
        if isPaused == animating { isPaused = !animating }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        renderer?.invalidatePalette()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderer?.invalidatePalette()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    private func updateScale() {
        renderer?.setScale(window?.backingScaleFactor ?? 2)
    }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        scene.hover(at: point, viewport: bounds.size)
        (scene.hovered == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
    }

    override func mouseExited(with event: NSEvent) {
        scene.hover(at: nil, viewport: bounds.size)
        NSCursor.arrow.set()
    }

    // MARK: Pointer

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        lastDragPoint = point
        scene.pointerDown(at: point, viewport: bounds.size, pans: event.modifierFlags.contains(.shift))
    }

    override func mouseDragged(with event: NSEvent) {
        drag(event)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastDragPoint = nil
        scene.pointerUp(at: point, viewport: bounds.size, clickCount: event.clickCount)
        scene.hover(at: point, viewport: bounds.size)
    }

    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastDragPoint = point
        scene.pointerDown(at: point, viewport: bounds.size, pans: true)
    }

    override func rightMouseDragged(with event: NSEvent) {
        drag(event)
    }

    override func rightMouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        lastDragPoint = nil
        // A secondary click never selects; it only ends the pan.
        scene.pointerUp(at: point, viewport: bounds.size, clickCount: 2)
    }

    private func drag(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let previous = lastDragPoint ?? point
        lastDragPoint = point
        scene.pointerDragged(
            to: point, delta: CGSize(width: point.x - previous.x, height: point.y - previous.y),
            viewport: bounds.size)
    }

    // MARK: Scroll and pinch

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let zooms = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option)
        scene.scroll(
            deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas, zooms: zooms,
            at: point, viewport: bounds.size)
    }

    override func magnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        scene.magnify(by: event.magnification, at: point, viewport: bounds.size)
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .leftArrow?: scene.turn(yawSteps: -1, pitchSteps: 0)
        case .rightArrow?: scene.turn(yawSteps: 1, pitchSteps: 0)
        case .upArrow?: scene.turn(yawSteps: 0, pitchSteps: -1)
        case .downArrow?: scene.turn(yawSteps: 0, pitchSteps: 1)
        default:
            switch event.charactersIgnoringModifiers ?? "" {
            case "f": scene.fit()
            // How far out from the selection to keep drawing: 0 is the whole graph again. The
            // digit is the count, which is the whole mnemonic.
            case "0": scene.setHopLimit(nil)
            case "1": scene.setHopLimit(1)
            case "2": scene.setHopLimit(2)
            case "3": scene.setHopLimit(3)
            case "\u{1B}": scene.onSelect?(nil)
            default: super.keyDown(with: event)
            }
        }
    }
}

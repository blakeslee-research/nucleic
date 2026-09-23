import AppKit
import Metal

/// The graph's label text, rasterized by AppKit and packed into one texture the label shader
/// samples — so names are drawn in the same GPU frame as the spheres they belong to, at the same
/// projected positions, and never lag a frame behind a turning picture the way a SwiftUI overlay
/// would.
///
/// Text is rendered by `NSAttributedString` rather than by a signed-distance-field font: the names
/// are wrapped identifiers at a fixed size, the count on screen is bounded by the label rationing,
/// and AppKit's rasterizer is the one whose output already matches the rest of the window.
///
/// One 8-bit coverage channel (white text on black, in a gray bitmap): color is applied in the
/// shader, so a name drawn dimmed, at full strength and as the selection all share one bitmap. Entries are packed on shelves; when the
/// atlas fills, it is cleared and the labels currently on screen are re-rasterized, which is a few
/// milliseconds once in a while rather than a cost per frame.
@MainActor
final class KnowledgeGraphLabelAtlas {
    struct Entry {
        /// u0, v0, u1, v1 into ``texture``.
        var uv: SIMD4<Float>
        /// The bitmap's size in points — the plate the text sits on, padding included.
        var size: CGSize
    }

    private struct Key: Hashable {
        var text: String
        var style: KnowledgeGraphFrame.LabelStyle
    }

    /// Square, and sized so a few hundred wrapped names fit at 2× before a clear is needed.
    static let side = 2048
    /// How wide a caption may get before it wraps onto another line.
    static let captionWidth: CGFloat = 104
    /// Room around the text inside its plate.
    private static let padding = CGSize(width: 3, height: 1.5)

    let texture: MTLTexture
    /// Backing scale the entries were rasterized at; a change (the window moved to another
    /// display) invalidates them all.
    private(set) var scale: CGFloat
    /// Bumped on every clear, so a caller holding entries can tell they went stale.
    private(set) var generation = 0

    private var entries: [Key: Entry] = [:]
    private var shelfX = 0
    private var shelfY = 0
    private var shelfHeight = 0

    init?(device: MTLDevice, scale: CGFloat) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: Self.side, height: Self.side, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        self.texture = texture
        self.scale = max(scale, 1)
    }

    func setScale(_ newScale: CGFloat) {
        let clamped = max(newScale, 1)
        guard clamped != scale else { return }
        scale = clamped
        clear()
    }

    /// Forget every entry. The texture's contents are left as they are — nothing points at them
    /// any more, and the next entries overwrite them.
    func clear() {
        entries.removeAll(keepingCapacity: true)
        shelfX = 0
        shelfY = 0
        shelfHeight = 0
        generation += 1
    }

    /// The atlas entry for `text` in `style`, rasterizing it on first use. Nil when the atlas is
    /// full: the caller clears it and asks again, with only the labels it is about to draw.
    func entry(for text: String, style: KnowledgeGraphFrame.LabelStyle) -> Entry? {
        let key = Key(text: text, style: style)
        if let existing = entries[key] { return existing }
        guard let bitmap = rasterize(text, style: style) else { return nil }
        if shelfX + bitmap.width > Self.side {
            shelfY += shelfHeight
            shelfX = 0
            shelfHeight = 0
        }
        guard shelfY + bitmap.height <= Self.side, bitmap.width <= Self.side else { return nil }
        bitmap.bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            texture.replace(
                region: MTLRegion(
                    origin: MTLOrigin(x: shelfX, y: shelfY, z: 0),
                    size: MTLSize(width: bitmap.width, height: bitmap.height, depth: 1)),
                mipmapLevel: 0, withBytes: base, bytesPerRow: bitmap.width)
        }
        let side = Float(Self.side)
        let entry = Entry(
            uv: SIMD4(
                Float(shelfX) / side, Float(shelfY) / side,
                Float(shelfX + bitmap.width) / side, Float(shelfY + bitmap.height) / side),
            size: bitmap.pointSize)
        entries[key] = entry
        shelfX += bitmap.width
        shelfHeight = max(shelfHeight, bitmap.height)
        return entry
    }

    private struct Bitmap {
        var bytes: [UInt8]
        var width: Int
        var height: Int
        var pointSize: CGSize
    }

    /// Wrapped, centered text with white glyphs on a transparent ground, in an alpha-only bitmap
    /// whose rows run top to bottom as the texture expects.
    private func rasterize(_ text: String, style: KnowledgeGraphFrame.LabelStyle) -> Bitmap? {
        let font: NSFont
        let maxWidth: CGFloat
        switch style {
        case .caption:
            font = .systemFont(ofSize: 10)
            maxWidth = Self.captionWidth
        case .captionEmphasized:
            font = .systemFont(ofSize: 10, weight: .semibold)
            maxWidth = Self.captionWidth
        case .group:
            // Bigger than a node's name and wider before it wraps: it labels a whole lobe, and it
            // is read at a zoom where nothing else on the picture is text.
            font = .systemFont(ofSize: 12, weight: .semibold)
            maxWidth = 150
        case .edge:
            font = .systemFont(ofSize: 9, weight: .medium)
            maxWidth = 240
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.white, .paragraphStyle: paragraph,
        ])
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let measured = attributed.boundingRect(
            with: CGSize(width: maxWidth, height: 60), options: options)
        let textWidth = min(ceil(measured.width), maxWidth)
        let textHeight = ceil(measured.height)
        guard textWidth > 0, textHeight > 0 else { return nil }
        let pointSize = CGSize(
            width: textWidth + Self.padding.width * 2,
            height: textHeight + Self.padding.height * 2)
        let width = Int((pointSize.width * scale).rounded(.up))
        let height = Int((pointSize.height * scale).rounded(.up))
        guard width > 0, height > 0 else { return nil }

        // One gray channel with white glyphs on the zeroed black ground *is* a coverage mask —
        // the same thing an alpha-only context would hold, without needing the nil color space
        // that context wants and the Swift overlay won't pass.
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                let context = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.setShouldSmoothFonts(false)
            context.scaleBy(x: scale, y: scale)
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            attributed.draw(
                with: CGRect(
                    x: Self.padding.width, y: Self.padding.height,
                    width: textWidth, height: textHeight),
                options: options)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard drawn else { return nil }
        // A bitmap context's memory runs top row first, whatever its drawing coordinates do, which
        // is the order the texture wants: no flip.
        return Bitmap(bytes: bytes, width: width, height: height, pointSize: pointSize)
    }
}

#if canImport(VideoToolbox)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import HydrangeaProtocol
import VideoToolbox

/// One decoded picture of a remote VM screen.
public struct VMScreenPicture: @unchecked Sendable {
    /// Immutable once decoded; shared read-only with the UI.
    public let image: CGImage
    public let overlay: VMScreenOverlay
    /// `"mac"` or `"linux"`.
    public let guest: String
    public let capturedAt: Date
}

/// The viewer end of `com.nucleic.view.vm-screen` (docs/REMOTE_LIVE_VIEWS.md §6.2), shared by the
/// Mac's VM Monitor and the phone's Screen sheet: decodes each frame off the main actor, asks the
/// host for a keyframe when the decoder loses its reference, and re-sizes the view when the pane
/// crosses a tier.
///
/// One receiver per open-and-reopen cycle of a panel; ``run(_:deliver:)`` drives one opened view
/// at a time.
public final class VMScreenReceiver: @unchecked Sendable {
    public enum Update: Sendable {
        case picture(VMScreenPicture)
        /// The last picture is still the screen. `overlay` says why it isn't moving.
        case unchanged(overlay: VMScreenOverlay?, capturedAt: Date?)
        /// The host has no picture to show.
        case status(VMScreenStatus)
    }

    /// A lost reference is re-requested at most this often; the host rate-limits too.
    static let keyframeRequestInterval: Duration = .seconds(1)

    private let lock = NSLock()
    private var params: VMScreenParams
    private var view: LiveView?
    /// The guest's aspect, from the last picture, so a resize is quantized the way the host will.
    private var aspect = 16.0 / 10.0

    public init(params: VMScreenParams) { self.params = params }

    /// What to open the next view with.
    public var currentParams: VMScreenParams { lock.withLock { params } }

    /// The pane is now `pixelWidth`×`pixelHeight` device pixels. Tells the host only when that
    /// changes the tier it would encode at, so a live resize sends one update, not hundreds.
    public func resize(pixelWidth: Int, pixelHeight: Int) async {
        let pending: (LiveView, VMScreenParams)? = lock.withLock {
            let before = Self.tier(params, aspect: aspect)
            params.maxPixelWidth = min(max(pixelWidth, 1), VMScreenParams.maxDimension)
            params.maxPixelHeight = min(max(pixelHeight, 1), VMScreenParams.maxDimension)
            guard Self.tier(params, aspect: aspect) != before, let view else { return nil }
            return (view, params)
        }
        if let (view, params) = pending { await view.update(params: params.json) }
    }

    /// Hold the view without it spending bandwidth, or resume it.
    public func setPaused(_ paused: Bool) async {
        guard let view = lock.withLock({ view }) else { return }
        await view.update(paused: paused)
    }

    private static func tier(_ params: VMScreenParams, aspect: Double) -> Int {
        min(
            VMScreenTier.width(forRequested: params.maxPixelWidth, relayed: false),
            VMScreenTier.width(
                forRequested: Int((Double(params.maxPixelHeight) * aspect).rounded(.up)),
                relayed: false))
    }

    /// Decode `view`'s frames until it ends, handing each result to `deliver`. Returns when the
    /// view finishes normally; throws what its frames throw.
    public func run(
        _ view: LiveView, deliver: @escaping @Sendable (Update) async -> Void
    ) async throws {
        lock.withLock { self.view = view }
        defer { lock.withLock { if self.view === view { self.view = nil } } }
        let decoder = VMScreenDecoder()
        defer { decoder.invalidate() }
        var epoch: String?
        var lastKeyframeRequest: ContinuousClock.Instant?
        for try await frame in view.frames {
            guard let header = VMScreenHeader(json: frame.body) else { continue }
            if frame.epoch != epoch {
                // A new producer: nothing the decoder holds belongs to its stream.
                epoch = frame.epoch
                decoder.invalidate()
            }
            let capturedAt = header.capturedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            if let status = header.status {
                decoder.invalidate()
                await deliver(.status(status))
                continue
            }
            if header.unchanged == true {
                await deliver(.unchanged(overlay: header.overlay, capturedAt: capturedAt))
                continue
            }
            guard let blob = frame.blob else { continue }
            switch decoder.decode(header, blob: blob) {
            case .picture(let image):
                if image.height > 0 {
                    let aspect = Double(image.width) / Double(image.height)
                    lock.withLock { self.aspect = aspect }
                }
                await deliver(.picture(VMScreenPicture(
                    image: image, overlay: header.overlay ?? .live, guest: header.guest ?? "mac",
                    capturedAt: capturedAt ?? Date())))
            case .needKeyframe:
                let now = ContinuousClock.now
                if lastKeyframeRequest.map({ now - $0 >= Self.keyframeRequestInterval }) ?? true {
                    lastKeyframeRequest = now
                    var ask = currentParams
                    ask.needKeyframe = true
                    await view.update(params: ask.json)
                }
            case .ignored:
                break
            }
        }
    }
}

/// Turns vm-screen blobs into pictures. Not thread-safe: one per ``VMScreenReceiver/run``.
final class VMScreenDecoder {
    enum Outcome {
        case picture(CGImage)
        /// The stream can't continue without an IDR.
        case needKeyframe
        case ignored
    }

    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    /// Whether the last H.264 frame decoded, so the next P-frame has its reference.
    private var haveReference = false

    deinit { invalidate() }

    func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        parameterSets = []
        haveReference = false
    }

    func decode(_ header: VMScreenHeader, blob: Data) -> Outcome {
        switch header.codec {
        case .jpeg: Self.jpeg(blob).map(Outcome.picture) ?? .ignored
        case .h264: h264(blob, keyframe: header.keyframe == true)
        case nil: .ignored
        }
    }

    static func jpeg(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        // Decode now, on this (background) thread, rather than lazily at first draw on the main one.
        return CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private func h264(_ blob: Data, keyframe: Bool) -> Outcome {
        var frame = blob
        if keyframe {
            guard let unpacked = VMScreenH264.unpackKeyframe(blob) else { return .needKeyframe }
            if session == nil || unpacked.parameterSets != parameterSets {
                invalidate()
                guard makeSession(parameterSets: unpacked.parameterSets) else { return .needKeyframe }
                parameterSets = unpacked.parameterSets
            }
            frame = unpacked.frame
        } else if !haveReference {
            return .needKeyframe
        }
        guard let image = decodeFrame(frame) else {
            haveReference = false
            return .needKeyframe
        }
        haveReference = true
        return .picture(image)
    }

    private func makeSession(parameterSets sets: [Data]) -> Bool {
        let buffers = sets.map { data -> UnsafeMutablePointer<UInt8> in
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(data.count, 1))
            data.copyBytes(to: buffer, count: data.count)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var description: CMFormatDescription?
        let status = pointers.withUnsafeBufferPointer { pointers in
            sizes.withUnsafeBufferPointer { sizes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
                    parameterSetPointers: pointers.baseAddress!,
                    parameterSetSizes: sizes.baseAddress!,
                    // The host's VideoToolbox writes 4-byte AVCC lengths.
                    nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { return false }
        let attributes = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ] as CFDictionary
        var created: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description,
            decoderSpecification: nil, imageBufferAttributes: attributes,
            outputCallback: nil, decompressionSessionOut: &created) == noErr,
            let created
        else { return false }
        VTSessionSetProperty(
            created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        session = created
        return true
    }

    private final class DecodeResult: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: CGImage?
        var image: CGImage? { lock.withLock { stored } }
        func set(_ image: CGImage?) { lock.withLock { stored = image } }
    }

    private func decodeFrame(_ data: Data) -> CGImage? {
        guard let session, let format, !data.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == kCMBlockBufferNoErr,
            let block
        else { return nil }
        let copied = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                dataLength: data.count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample
        else { return nil }
        let result = DecodeResult()
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else { return }
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(imageBuffer, options: nil, imageOut: &image)
            result.set(image)
        }
        guard status == noErr else { return nil }
        // Without the asynchronous flag the handler has run by now; this makes it certain.
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return result.image
    }
}
#endif

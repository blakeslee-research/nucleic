#if canImport(VideoToolbox)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import NucleicLiveViews
import UniformTypeIdentifiers
import VideoToolbox

/// Framebuffer → tier-sized pixels, and the change thumbnail. Pure CoreGraphics on the caller's
/// thread; nothing here touches the main actor.
enum VMScreenRaster {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let bgra = CGImageAlphaInfo.premultipliedFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue

    /// The luma thumbnail ``VMScreenChange`` compares, drawn from the whole framebuffer at low
    /// interpolation: it only has to move when the screen does.
    static func thumbnail(_ image: CGImage) -> [UInt8]? {
        let width = VMScreenChange.thumbnailWidth, height = VMScreenChange.thumbnailHeight
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    /// Draw `image` scaled into a BGRA pixel buffer the encoder's pool handed out.
    static func draw(_ image: CGImage, into buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: sRGB,
            bitmapInfo: bgra)
        else { return false }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }

    static func jpeg(_ image: CGImage, width: Int, height: Int, quality: Double) -> Data? {
        let scaled: CGImage
        if image.width == width, image.height == height {
            scaled = image
        } else {
            guard let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: sRGB, bitmapInfo: bgra)
            else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let made = context.makeImage() else { return nil }
            scaled = made
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            destination, scaled,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }
}

/// One view's encoder (docs/REMOTE_LIVE_VIEWS.md §6.2). An actor, so a frame's scale and encode
/// run off the main actor and in order; the producer never has more than one in flight.
actor VMScreenEncoder {
    struct Output: Sendable {
        let codec: VMScreenCodec
        let blob: Data
        /// An H.264 IDR (its blob leads with the parameter sets). Always true for JPEG.
        let keyframe: Bool
        let width: Int
        let height: Int
    }

    struct Settings: Sendable, Equatable {
        var codec: VMScreenCodec
        var width: Int
        var height: Int
        var fps: Double
        var bitrate: Int
        var jpegQuality: Double
    }

    private var session: VTCompressionSession?
    private var sessionSettings: Settings?
    private var appliedBitrate = 0

    /// Encode one captured framebuffer. A size, codec, or rate change rebuilds or retunes the
    /// session; a rebuilt session's first frame is an IDR whatever `forceKeyframe` says.
    func encode(
        _ image: UncheckedSendableBox<CGImage>, settings: Settings, forceKeyframe: Bool,
        capturedAtMs: Int64
    ) -> Output? {
        switch settings.codec {
        case .jpeg:
            invalidate()
            guard let blob = VMScreenRaster.jpeg(
                image.value, width: settings.width, height: settings.height,
                quality: settings.jpegQuality)
            else { return nil }
            return Output(
                codec: .jpeg, blob: blob, keyframe: true, width: settings.width,
                height: settings.height)
        case .h264:
            return encodeH264(
                image.value, settings: settings, forceKeyframe: forceKeyframe,
                capturedAtMs: capturedAtMs)
        }
    }

    func invalidate() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        sessionSettings = nil
        appliedBitrate = 0
    }

    // MARK: H.264

    private func encodeH264(
        _ image: CGImage, settings: Settings, forceKeyframe: Bool, capturedAtMs: Int64
    ) -> Output? {
        var forceKeyframe = forceKeyframe
        if let current = sessionSettings,
            current.width != settings.width || current.height != settings.height
                || current.codec != settings.codec
        {
            invalidate()
        }
        if session == nil {
            guard let made = Self.makeSession(settings: settings) else { return nil }
            session = made
            forceKeyframe = true
        }
        guard let session else { return nil }
        if sessionSettings?.bitrate != settings.bitrate || appliedBitrate == 0 {
            Self.applyRate(session, bitrate: settings.bitrate, fps: settings.fps)
            appliedBitrate = settings.bitrate
        }
        sessionSettings = settings

        guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { return nil }
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard let pixelBuffer, VMScreenRaster.draw(image, into: pixelBuffer) else { return nil }

        let pts = CMTime(value: capturedAtMs, timescale: 1000)
        let result = EncodeResult()
        let frameProperties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: frameProperties, infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            result.set(Self.extract(sampleBuffer))
        }
        guard status == noErr else {
            invalidate()
            return nil
        }
        // No reordering and real-time mode: this returns as soon as the one frame is out, and
        // after it the handler has run.
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        guard let frame = result.get() else { return nil }
        let blob = frame.keyframe
            ? VMScreenH264.packKeyframe(parameterSets: frame.parameterSets, frame: frame.data)
            : frame.data
        return Output(
            codec: .h264, blob: blob, keyframe: frame.keyframe, width: settings.width,
            height: settings.height)
    }

    private struct Frame: Sendable {
        let data: Data
        let keyframe: Bool
        let parameterSets: [Data]
    }

    private final class EncodeResult: @unchecked Sendable {
        private let lock = NSLock()
        private var frame: Frame?
        func set(_ frame: Frame?) { lock.withLock { self.frame = frame } }
        func get() -> Frame? { lock.withLock { frame } }
    }

    private static func makeSession(settings: Settings) -> VTCompressionSession? {
        var encoderSpec: [CFString: Any] = [:]
        if #available(macOS 11.3, iOS 14.5, *) {
            // Low-latency rate control: no frame reordering, no lookahead, a rate the encoder
            // holds per frame rather than over a window — what a live screen over a thin link
            // wants.
            encoderSpec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        let sourceAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: settings.width,
            kCVPixelBufferHeightKey: settings.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(settings.width), height: Int32(settings.height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: sourceAttributes as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        guard status == noErr, let session else { return nil }

        func set(_ key: CFString, _ value: CFTypeRef) -> Bool {
            VTSessionSetProperty(session, key: key, value: value) == noErr
        }
        _ = set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        _ = set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        // Constrained High: CABAC and 8×8 transforms (the bulk of High's gain on screen content)
        // without B-frames, which reordering would need anyway. Every Apple decoder has it.
        if !set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel) {
            _ = set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
        }
        // Keyframes come when needed (a new viewer, a resync, a lost reference); a periodic one is
        // only a bound on how long a silent corruption could last.
        _ = set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 10 as CFNumber)
        _ = set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 600 as CFNumber)
        _ = set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        _ = set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        _ = set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        applyRate(session, bitrate: settings.bitrate, fps: settings.fps)
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    private static func applyRate(_ session: VTCompressionSession, bitrate: Int, fps: Double) {
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        // A hard ceiling a little over the average, per second: an idle screen that suddenly
        // scrolls must not burst a whole second's budget into one frame.
        let bytesPerSecond = Double(bitrate) / 8 * 1.5
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_DataRateLimits,
            value: [bytesPerSecond as CFNumber, 1.0 as CFNumber] as CFArray)
        VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
    }

    private static func extract(_ sample: CMSampleBuffer) -> Frame? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(
                block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr else { return nil }

        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first,
            let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool
        {
            keyframe = !notSync
        }
        var sets: [Data] = []
        if keyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil) == noErr, let pointer
                {
                    sets.append(Data(bytes: pointer, count: size))
                }
            }
            if sets.count < 2 { return nil }
        }
        return Frame(data: data, keyframe: keyframe, parameterSets: sets)
    }
}
#endif

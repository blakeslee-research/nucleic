import Foundation
import HydrangeaProtocol

// The wire schema of `com.nucleic.view.vm-screen` (docs/REMOTE_LIVE_VIEWS.md §6.2), plus the
// pure policy both ends share: the tier ladder, the per-path budgets, H.264 blob framing, the
// change metric, and the adaptive-bitrate controller. NucleicProtocol-only, so it builds and
// tests everywhere; the capture, encode, and decode that need Apple frameworks live beside
// their callers.
//
// Frames:
// - JPEG: every picture is a `replace` (the mux drops superseded ones behind congestion).
// - H.264: an IDR is a `replace` whose blob leads with the parameter sets
//   (``VMScreenH264/packKeyframe(parameterSets:frame:)``); a P-frame is an `append` of AVCC
//   NAL units. A viewer must never decode a P-frame whose predecessor it didn't get, and the mux
//   only ever drops appends as a run followed by a resync, which the producer answers with an IDR.
// - State and heartbeats are `event`s with no blob: they must not supersede queued P-frames.

/// What a VM screen view asks for. Rides the view's `params`; an update replaces it whole.
public struct VMScreenParams: Codable, Sendable, Equatable {
    public static let maxDimension = 4096

    /// The viewer's pane in device pixels. The host picks the ladder tier at or above the width
    /// and never upscales past the guest.
    public var maxPixelWidth: Int
    public var maxPixelHeight: Int
    /// A ceiling below the path's. Nil takes the path's.
    public var maxFps: Double?
    /// Codecs the viewer decodes, most preferred first (``VMScreenCodec`` raw values).
    public var codecs: [String]
    /// "Optimize remote streaming" (§10.1): change detection and adaptive bitrate.
    public var optimize: Bool
    /// The viewer's decoder lost its reference picture; send an IDR. Only meaningful in an update.
    public var needKeyframe: Bool

    public init(
        maxPixelWidth: Int = 1280, maxPixelHeight: Int = 800, maxFps: Double? = nil,
        codecs: [String] = [VMScreenCodec.h264.rawValue, VMScreenCodec.jpeg.rawValue],
        optimize: Bool = true, needKeyframe: Bool = false
    ) {
        self.maxPixelWidth = maxPixelWidth
        self.maxPixelHeight = maxPixelHeight
        self.maxFps = maxFps
        self.codecs = codecs
        self.optimize = optimize
        self.needKeyframe = needKeyframe
    }

    /// What a viewer with the given pane and setting asks for: H.264 first when optimizing, plain
    /// JPEG otherwise.
    public static func viewer(pixelWidth: Int, pixelHeight: Int, optimize: Bool) -> Self {
        VMScreenParams(
            maxPixelWidth: pixelWidth, maxPixelHeight: pixelHeight,
            codecs: optimize
                ? [VMScreenCodec.h264.rawValue, VMScreenCodec.jpeg.rawValue]
                : [VMScreenCodec.jpeg.rawValue],
            optimize: optimize)
    }

    /// Parse and clamp. Malformed params are the defaults rather than a refusal.
    public init(json: JSONValue) {
        let parsed = (try? LiveViewJSON.decode(Self.self, from: json)) ?? Self()
        self = parsed
        maxPixelWidth = min(max(parsed.maxPixelWidth, 1), Self.maxDimension)
        maxPixelHeight = min(max(parsed.maxPixelHeight, 1), Self.maxDimension)
        if let fps = parsed.maxFps { maxFps = fps.isFinite ? min(max(fps, 0.1), 60) : nil }
        if codecs.isEmpty { codecs = [VMScreenCodec.jpeg.rawValue] }
    }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }

    /// The first codec in the viewer's list that `available` offers.
    public func codec(from available: [VMScreenCodec]) -> VMScreenCodec? {
        codecs.lazy.compactMap(VMScreenCodec.init(rawValue:)).first(where: available.contains)
    }

    /// Whether `other` differs only in what a live producer can apply without starting over.
    public func sameStream(as other: Self) -> Bool {
        codecs == other.codecs && optimize == other.optimize
    }

    enum CodingKeys: String, CodingKey {
        case maxPixelWidth, maxPixelHeight, maxFps, codecs, optimize, needKeyframe
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxPixelWidth = try c.decodeIfPresent(Int.self, forKey: .maxPixelWidth) ?? 1280
        maxPixelHeight = try c.decodeIfPresent(Int.self, forKey: .maxPixelHeight) ?? 800
        maxFps = try c.decodeIfPresent(Double.self, forKey: .maxFps)
        codecs = try c.decodeIfPresent([String].self, forKey: .codecs)
            ?? [VMScreenCodec.jpeg.rawValue]
        optimize = try c.decodeIfPresent(Bool.self, forKey: .optimize) ?? false
        needKeyframe = try c.decodeIfPresent(Bool.self, forKey: .needKeyframe) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(maxPixelWidth, forKey: .maxPixelWidth)
        try c.encode(maxPixelHeight, forKey: .maxPixelHeight)
        try c.encodeIfPresent(maxFps, forKey: .maxFps)
        try c.encode(codecs, forKey: .codecs)
        try c.encode(optimize, forKey: .optimize)
        if needKeyframe { try c.encode(true, forKey: .needKeyframe) }
    }
}

public enum VMScreenCodec: String, Codable, Sendable, CaseIterable {
    case h264
    case jpeg
}

/// Why a frozen-looking screen is frozen — the same four states the local monitor overlays.
public enum VMScreenOverlay: String, Codable, Sendable, CaseIterable {
    case live
    /// Busy with headless exec work; the screen is static on purpose.
    case background
    /// Powered on, with no agent operation in flight.
    case waiting
    /// Suspended; the picture is the still grabbed as it paused.
    case paused

    /// How often the host captures in this state, before any viewer or path ceiling.
    public var captureCeiling: Double {
        switch self {
        case .live: 15
        case .background: 4
        case .waiting, .paused: 0.5
        }
    }
}

/// The session has no picture to show, and why.
public enum VMScreenStatus: String, Codable, Sendable, CaseIterable {
    /// Neither of the session's guests is running.
    case notRunning
    /// A guest is up but hasn't produced a frame.
    case booting
    /// A guest is up but its framebuffer can't be captured.
    case noSignal
}

/// A frame's `body`. Picture frames carry `codec`, `w`, `h`, and `capturedAt`; an `event` carries
/// `status` (no picture) or `unchanged` (a heartbeat over the last picture).
public struct VMScreenHeader: Codable, Sendable, Equatable {
    public static let kind = "vm-screen"

    public var kind: String = Self.kind
    public var codec: VMScreenCodec?
    public var w: Int?
    public var h: Int?
    /// Capture time, ms since 1970. Also the H.264 presentation time.
    public var capturedAt: Int64?
    public var overlay: VMScreenOverlay?
    /// Which guest: `"mac"` or `"linux"`.
    public var guest: String?
    /// The H.264 blob leads with parameter sets.
    public var keyframe: Bool?
    public var unchanged: Bool?
    public var status: VMScreenStatus?

    public init(
        codec: VMScreenCodec? = nil, w: Int? = nil, h: Int? = nil, capturedAt: Int64? = nil,
        overlay: VMScreenOverlay? = nil, guest: String? = nil, keyframe: Bool? = nil,
        unchanged: Bool? = nil, status: VMScreenStatus? = nil
    ) {
        self.codec = codec
        self.w = w
        self.h = h
        self.capturedAt = capturedAt
        self.overlay = overlay
        self.guest = guest
        self.keyframe = keyframe
        self.unchanged = unchanged
        self.status = status
    }

    public init?(json: JSONValue) {
        guard let header = try? LiveViewJSON.decode(Self.self, from: json),
            header.kind == Self.kind
        else { return nil }
        self = header
    }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }
}

/// The resolutions a screen is encoded at. Viewers are quantized onto it, so a handful of
/// encoders serve any number of viewers and a pane resize a few pixels wide changes nothing.
public enum VMScreenTier {
    public static let ladder = [480, 800, 1280, 1920]
    /// The relay's cap, fixed (docs/REMOTE_LIVE_VIEWS.md §16).
    public static let relayedMaxWidth = 800

    /// The ladder width for a pane `requested` pixels wide: the smallest at or above it, capped
    /// by the path.
    public static func width(forRequested requested: Int, relayed: Bool) -> Int {
        let cap = relayed ? relayedMaxWidth : ladder[ladder.count - 1]
        let width = ladder.first { $0 >= requested } ?? ladder[ladder.count - 1]
        return min(width, cap)
    }

    /// The encoded size of a `source`-sized guest for a viewer asking `maxWidth`×`maxHeight`:
    /// aspect preserved, never larger than the guest, both sides even (4:2:0 needs it).
    public static func size(
        source: (width: Int, height: Int), maxWidth: Int, maxHeight: Int, relayed: Bool
    ) -> (width: Int, height: Int) {
        guard source.width > 0, source.height > 0 else { return (2, 2) }
        let tier = width(forRequested: maxWidth, relayed: relayed)
        // Height binds when the pane is taller-than-wide relative to the guest: pick the tier
        // that covers the height instead.
        let aspect = Double(source.width) / Double(source.height)
        let byHeight = width(
            forRequested: Int((Double(maxHeight) * aspect).rounded(.up)), relayed: relayed)
        let target = min(max(min(tier, byHeight), ladder[0]), source.width)
        let scale = Double(target) / Double(source.width)
        let w = max(2, Int((Double(source.width) * scale).rounded()) & ~1)
        let h = max(2, Int((Double(source.height) * scale).rounded()) & ~1)
        return (w, h)
    }
}

/// What one path may spend on a screen (docs/REMOTE_LIVE_VIEWS.md §6.2). Fixed, not adjustable.
public struct VMScreenBudget: Sendable, Equatable {
    public let maxFps: Double
    /// H.264 target, bits per second.
    public let bitrate: Int
    public let jpegQuality: Double

    public static let lan = VMScreenBudget(maxFps: 15, bitrate: 4_000_000, jpegQuality: 0.65)
    public static let wideArea = VMScreenBudget(maxFps: 10, bitrate: 2_000_000, jpegQuality: 0.6)
    public static let relayed = VMScreenBudget(maxFps: 1, bitrate: 256_000, jpegQuality: 0.45)

    public static func forPath(_ path: LiveViewPath) -> VMScreenBudget {
        switch path.pathClass {
        case .relayed: .relayed
        case .local: path.budgetBytesPerSecond == nil ? .lan : .wideArea
        }
    }

    /// The bitrate scaled to the encoded area: the table is for a 1920-wide picture, and a
    /// 480-wide one needs about a sixteenth of it for the same quality.
    public func bitrate(width: Int, height: Int) -> Int {
        let area = Double(width * height) / Double(1920 * 1200)
        return max(64_000, min(bitrate, Int(Double(bitrate) * max(area, 0.0625).squareRoot())))
    }
}

/// H.264 blob framing. VideoToolbox emits AVCC (4-byte big-endian length before each NAL unit)
/// and keeps the parameter sets in the format description; a keyframe blob carries them in
/// front so the viewer never needs a side channel.
public enum VMScreenH264 {
    /// `count` (1 byte), then each parameter set behind a 2-byte big-endian length, then `frame`.
    public static func packKeyframe(parameterSets: [Data], frame: Data) -> Data {
        var out = Data(capacity: frame.count + parameterSets.reduce(1) { $0 + $1.count + 2 })
        out.append(UInt8(min(parameterSets.count, 255)))
        for set in parameterSets.prefix(255) {
            let length = UInt16(min(set.count, Int(UInt16.max)))
            out.append(UInt8(length >> 8))
            out.append(UInt8(length & 0xFF))
            out.append(set.prefix(Int(length)))
        }
        out.append(frame)
        return out
    }

    /// The parameter sets and the AVCC frame, or nil when the blob is malformed.
    public static func unpackKeyframe(_ blob: Data) -> (parameterSets: [Data], frame: Data)? {
        let bytes = [UInt8](blob)
        guard let count = bytes.first, count >= 2 else { return nil }
        var index = 1
        var sets: [Data] = []
        for _ in 0..<count {
            guard index + 2 <= bytes.count else { return nil }
            let length = Int(bytes[index]) << 8 | Int(bytes[index + 1])
            index += 2
            guard length > 0, index + length <= bytes.count else { return nil }
            sets.append(Data(bytes[index..<(index + length)]))
            index += length
        }
        return (sets, Data(bytes[index...]))
    }
}

/// The change metric on a small luma thumbnail, compared against the last one *sent*: changed when
/// any thumbnail pixel moved past the noise floor. Captures of one framebuffer are deterministic,
/// so a static screen scores exactly nothing; the floor only absorbs scaling jitter. It is
/// deliberately not an average — a heartbeat carries no picture, so a small change the metric
/// averaged away (one typed character) would never reach the viewer.
public enum VMScreenChange {
    public static let thumbnailWidth = 64
    public static let thumbnailHeight = 40
    /// A thumbnail pixel moving this much or less is noise.
    public static let noiseFloor = 3
    /// A static screen still sends a heartbeat this often, so the viewer can say how fresh it is.
    public static let heartbeatInterval: Duration = .seconds(5)

    public static func changed(_ a: [UInt8]?, _ b: [UInt8]?) -> Bool {
        guard let a, let b, a.count == b.count, !a.isEmpty else { return true }
        return zip(a, b).contains { abs(Int($0) - Int($1)) > noiseFloor }
    }
}

/// Adaptive bitrate from credit (§6.2): a viewer that keeps its producer waiting for credit is
/// getting more than its link carries. Fed once per captured frame; decides once a second.
public struct VMScreenBitrateController: Sendable, Equatable {
    public let target: Int
    public private(set) var current: Int
    private var congested = 0
    private var observed = 0
    private var calmSeconds = 0

    public static let floorFraction = 0.25
    public static let stepDown = 0.8
    public static let stepUp = 1.1
    public static let calmSecondsBeforeRaise = 5

    public init(target: Int) {
        self.target = target
        self.current = target
    }

    /// One frame's outcome: whether the view was congested when it was ready.
    public mutating func observe(congested wasCongested: Bool) {
        observed += 1
        if wasCongested { congested += 1 }
    }

    /// Close the one-second window. Returns the new bitrate when it changed.
    public mutating func tick() -> Int? {
        defer {
            congested = 0
            observed = 0
        }
        let previous = current
        if observed > 0, congested * 2 >= observed, congested > 0 {
            calmSeconds = 0
            let floor = Int(Double(target) * Self.floorFraction)
            current = max(floor, Int(Double(current) * Self.stepDown))
        } else if congested == 0 {
            calmSeconds += 1
            if calmSeconds >= Self.calmSecondsBeforeRaise, current < target {
                current = min(target, Int(Double(current) * Self.stepUp))
                calmSeconds = 0
            }
        }
        return current == previous ? nil : current
    }
}

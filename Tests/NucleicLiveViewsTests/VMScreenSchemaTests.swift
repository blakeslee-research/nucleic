import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("VM screen schema")
struct VMScreenSchemaTests {
    @Test("params round-trip, clamp, and default malformed input")
    func params() {
        let params = VMScreenParams.viewer(pixelWidth: 1170, pixelHeight: 2532, optimize: true)
        #expect(VMScreenParams(json: params.json) == params)
        #expect(params.codec(from: [.jpeg, .h264]) == .h264)
        #expect(params.codec(from: [.jpeg]) == .jpeg)

        let plain = VMScreenParams.viewer(pixelWidth: 800, pixelHeight: 600, optimize: false)
        #expect(plain.codec(from: VMScreenCodec.allCases) == .jpeg)
        #expect(!plain.sameStream(as: params))

        let clamped = VMScreenParams(json: .object([
            "maxPixelWidth": .number(100_000), "maxPixelHeight": .number(-4),
            "maxFps": .number(1_000), "codecs": .array([]),
        ]))
        #expect(clamped.maxPixelWidth == VMScreenParams.maxDimension)
        #expect(clamped.maxPixelHeight == 1)
        #expect(clamped.maxFps == 60)
        #expect(clamped.codecs == ["jpeg"])
        #expect(VMScreenParams(json: .string("junk")) == VMScreenParams())
    }

    @Test("headers round-trip and reject another kind")
    func headers() {
        let header = VMScreenHeader(
            codec: .h264, w: 800, h: 500, capturedAt: 1_780_000_000_000, overlay: .live,
            guest: "mac", keyframe: true)
        #expect(VMScreenHeader(json: header.json) == header)
        #expect(VMScreenHeader(json: .object(["kind": .string("shell-snapshot")])) == nil)
        let status = VMScreenHeader(status: .notRunning)
        #expect(VMScreenHeader(json: status.json)?.status == .notRunning)
    }

    @Test("tiers quantize onto the ladder, cap on the relay, and never upscale")
    func tiers() {
        #expect(VMScreenTier.width(forRequested: 300, relayed: false) == 480)
        #expect(VMScreenTier.width(forRequested: 801, relayed: false) == 1280)
        #expect(VMScreenTier.width(forRequested: 5000, relayed: false) == 1920)
        #expect(VMScreenTier.width(forRequested: 1920, relayed: true) == 800)

        let guest = (width: 3840, height: 2400)
        let lan = VMScreenTier.size(source: guest, maxWidth: 1200, maxHeight: 2000, relayed: false)
        #expect(lan.width == 1280 && lan.height == 800)
        let relay = VMScreenTier.size(source: guest, maxWidth: 1200, maxHeight: 2000, relayed: true)
        #expect(relay.width == 800 && relay.height == 500)
        // A short, wide pane is bound by its height.
        let short = VMScreenTier.size(source: guest, maxWidth: 3000, maxHeight: 300, relayed: false)
        #expect(short.width == 480 && short.height == 300)
        // A small guest is sent as-is, even-sided.
        let small = VMScreenTier.size(
            source: (width: 1023, height: 767), maxWidth: 1920, maxHeight: 1200, relayed: false)
        #expect(small.width == 1022 && small.height == 766)
    }

    @Test("path budgets and area-scaled bitrate")
    func budgets() {
        #expect(VMScreenBudget.forPath(.lan) == .lan)
        #expect(VMScreenBudget.forPath(.relayed) == .relayed)
        #expect(VMScreenBudget.forPath(
            LiveViewPath(pathClass: .local, budgetBytesPerSecond: 8 << 20)) == .wideArea)
        #expect(VMScreenBudget.lan.bitrate(width: 1920, height: 1200) == 4_000_000)
        #expect(VMScreenBudget.lan.bitrate(width: 480, height: 300) == 1_000_000)
        #expect(VMScreenBudget.relayed.bitrate(width: 800, height: 500) < 256_000)
    }

    @Test("keyframe blobs carry their parameter sets")
    func h264Framing() throws {
        let sps = Data([0x67, 0x64, 0x00, 0x1F])
        let pps = Data([0x68, 0xEE, 0x3C, 0x80])
        let frame = Data([0, 0, 0, 3, 0x65, 0x88, 0x84])
        let blob = VMScreenH264.packKeyframe(parameterSets: [sps, pps], frame: frame)
        let unpacked = try #require(VMScreenH264.unpackKeyframe(blob))
        #expect(unpacked.parameterSets == [sps, pps])
        #expect(unpacked.frame == frame)
        #expect(VMScreenH264.unpackKeyframe(Data([2, 0, 9, 1])) == nil)
        #expect(VMScreenH264.unpackKeyframe(Data()) == nil)
    }

    @Test("the change metric ignores scaling jitter and catches even a small change")
    func change() {
        let a = [UInt8](repeating: 100, count: 64 * 40)
        let jitter = a.enumerated().map { UInt8(Int($1) + ($0 % 7) - 3) }
        var keystroke = a
        keystroke[1234] = 140
        var window = a
        for i in 0..<800 { window[i] = 20 }
        #expect(!VMScreenChange.changed(a, a))
        #expect(!VMScreenChange.changed(a, jitter))
        #expect(VMScreenChange.changed(a, keystroke))
        #expect(VMScreenChange.changed(a, window))
        #expect(VMScreenChange.changed(nil, a))
        #expect(VMScreenChange.changed(a, Array(a.prefix(10))))
    }

    @Test("bitrate backs off under congestion, floors, and recovers after calm")
    func bitrate() {
        var controller = VMScreenBitrateController(target: 1_000_000)
        for _ in 0..<10 { controller.observe(congested: true) }
        #expect(controller.tick() == 800_000)
        for _ in 0..<20 {
            controller.observe(congested: true)
            _ = controller.tick()
        }
        #expect(controller.current == 250_000)
        for _ in 0..<4 {
            controller.observe(congested: false)
            #expect(controller.tick() == nil)
        }
        controller.observe(congested: false)
        #expect(controller.tick() == 275_000)
        for _ in 0..<200 {
            controller.observe(congested: false)
            _ = controller.tick()
        }
        #expect(controller.current == 1_000_000)
    }
}

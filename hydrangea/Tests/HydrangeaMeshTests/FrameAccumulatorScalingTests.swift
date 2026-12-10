import Foundation
import Testing
import HydrangeaProtocol

/// OPT-0.1b: `FrameAccumulator.push` used to cut the consumed prefix off the front of its buffer
/// after every frame, so one push of many small frames moved the rest of the buffer once per
/// frame (quadratic). It now keeps a read offset and compacts only when the prefix is worth a
/// move. These tests hold the behaviour to the old implementation, kept below as a reference, for
/// randomised stream and split points, the frame cap, and the memory a large frame leaves behind.
@Suite struct FrameAccumulatorScalingTests {
    // MARK: Reference

    /// `FrameAccumulator` exactly as it was before the change.
    private final class ReferenceFrameAccumulator {
        private var buffer = Data()
        private let maxFrameSize: Int

        init(maxFrameSize: Int = WireFraming.maxFrameSize) {
            self.maxFrameSize = maxFrameSize
        }

        var bufferedByteCount: Int { buffer.count }

        func push(_ data: Data) throws -> [Data] {
            buffer.append(data)
            var frames: [Data] = []
            while true {
                guard buffer.count >= 4 else { break }
                let len = buffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                let length = Int(len)
                if length > maxFrameSize {
                    throw FrameAccumulator.FramingError.frameTooLarge(length)
                }
                guard buffer.count >= 4 + length else { break }
                let start = buffer.index(buffer.startIndex, offsetBy: 4)
                let end = buffer.index(start, offsetBy: length)
                frames.append(Data(buffer[start..<end]))
                buffer.removeSubrange(buffer.startIndex..<end)
            }
            return frames
        }
    }

    /// A reproducible generator, so a failing seed can be replayed.
    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func framed(_ payloads: [Data]) -> Data {
        payloads.reduce(into: Data()) { $0.append(WireFraming.frame($1)) }
    }

    private static func randomPayload(_ rng: inout SplitMix, size: Int) -> Data {
        Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &rng) })
    }

    /// Payload sizes weighted toward small frames, with the odd empty one and the odd large one
    /// (the large ones are what push the consumed prefix past the compaction floor).
    private static func randomSize(_ rng: inout SplitMix) -> Int {
        switch Int.random(in: 0..<100, using: &rng) {
        case 0..<5: return 0
        case 5..<85: return Int.random(in: 1...200, using: &rng)
        case 85..<97: return Int.random(in: 201...6_000, using: &rng)
        default: return Int.random(in: 60_000...200_000, using: &rng)
        }
    }

    private static func randomChunks(_ stream: Data, _ rng: inout SplitMix) -> [Data] {
        var chunks: [Data] = []
        var offset = stream.startIndex
        while offset < stream.endIndex {
            let size: Int
            switch Int.random(in: 0..<10, using: &rng) {
            case 0: size = 1
            case 1...6: size = Int.random(in: 2...3_000, using: &rng)
            case 7, 8: size = Int.random(in: 3_001...150_000, using: &rng)
            default: size = Int.random(in: 150_001...600_000, using: &rng)
            }
            let end = min(stream.endIndex, offset + size)
            chunks.append(stream.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }

    // MARK: Same frames, same errors, bounded memory

    @Test(arguments: 0..<40)
    func framesAreIdenticalBeforeAndAfter(seed: Int) throws {
        var rng = SplitMix(state: UInt64(seed) &+ 1)
        let cap = 300_000
        let payloads = (0..<Int.random(in: 1...400, using: &rng)).map { _ in
            Self.randomPayload(&rng, size: Self.randomSize(&rng))
        }
        let stream = Self.framed(payloads)
        let reference = ReferenceFrameAccumulator(maxFrameSize: cap)
        let accumulator = FrameAccumulator(maxFrameSize: cap)

        var delivered: [Data] = []
        for chunk in Self.randomChunks(stream, &rng) {
            let expected = try reference.push(chunk)
            let actual = try accumulator.push(chunk)
            #expect(actual == expected)
            delivered += actual
            // Held bytes: at most what is unconsumed twice over plus the compaction floor.
            #expect(
                accumulator.heldByteCount
                    <= 2 * reference.bufferedByteCount + FrameAccumulator.heldByteSlack)
        }
        #expect(delivered == payloads)
        // Everything delivered and nothing left over: the buffer is emptied, not kept.
        #expect(reference.bufferedByteCount == 0)
        #expect(accumulator.heldByteCount == 0)
    }

    @Test func aPartialFrameSurvivesEverySplitPoint() throws {
        var rng = SplitMix(state: 99)
        let payloads = [
            Self.randomPayload(&rng, size: 0), Self.randomPayload(&rng, size: 7),
            Self.randomPayload(&rng, size: 31),
        ]
        let stream = Self.framed(payloads)
        for first in 0...stream.count {
            for second in first...stream.count {
                let accumulator = FrameAccumulator()
                var got: [Data] = []
                got += try accumulator.push(stream.subdata(in: 0..<first))
                got += try accumulator.push(stream.subdata(in: first..<second))
                got += try accumulator.push(stream.subdata(in: second..<stream.count))
                #expect(got == payloads, "split at \(first), \(second)")
            }
        }
    }

    @Test(arguments: 0..<20)
    func theFrameCapIsEnforcedAtTheSamePointWithTheSameState(seed: Int) throws {
        var rng = SplitMix(state: UInt64(seed) &+ 1_000)
        let cap = 5_000
        var payloads = (0..<Int.random(in: 0...30, using: &rng)).map { _ in
            Self.randomPayload(&rng, size: Int.random(in: 0...300, using: &rng))
        }
        payloads.shuffle(using: &rng)
        var stream = Self.framed(payloads)
        // The frame past the cap: only its length prefix needs to arrive.
        let overLength = cap + 1 + Int.random(in: 0...1_000_000, using: &rng)
        stream.append(contentsOf: withUnsafeBytes(of: UInt32(overLength).bigEndian) { Data($0) })
        stream.append(Self.randomPayload(&rng, size: Int.random(in: 0...50, using: &rng)))

        let reference = ReferenceFrameAccumulator(maxFrameSize: cap)
        let accumulator = FrameAccumulator(maxFrameSize: cap)
        var refused = 0
        for chunk in Self.randomChunks(stream, &rng) {
            let expected = Result { try reference.push(chunk) }
            let actual = Result { try accumulator.push(chunk) }
            switch (expected, actual) {
            case (.success(let want), .success(let got)):
                #expect(got == want)
            case (.failure(let want), .failure(let got)):
                #expect(got as? FrameAccumulator.FramingError
                    == want as? FrameAccumulator.FramingError)
                #expect(
                    got as? FrameAccumulator.FramingError == .frameTooLarge(overLength))
                refused += 1
            default:
                Issue.record("one threw and the other did not: \(expected) vs \(actual)")
            }
        }
        // Once the prefix has arrived every later push throws again, in both.
        #expect(refused >= 1)
    }

    @Test func aHugeLengthNeitherOverflowsNorRunsPastTheBuffer() throws {
        let huge = Data([0xFF, 0xFF, 0xFF, 0xFF, 1, 2, 3])
        // Under the default cap: refused as before.
        #expect(throws: FrameAccumulator.FramingError.frameTooLarge(Int(UInt32.max))) {
            try FrameAccumulator().push(huge)
        }
        // With no cap at all the frame is simply not complete: nothing comes out, nothing traps.
        let uncapped = FrameAccumulator(maxFrameSize: .max)
        let reference = ReferenceFrameAccumulator(maxFrameSize: .max)
        for chunk in [huge.prefix(2), huge.dropFirst(2).prefix(3), huge.suffix(2)] {
            #expect(try uncapped.push(Data(chunk)) == (try reference.push(Data(chunk))))
        }
        #expect(uncapped.heldByteCount == huge.count)
    }

    /// What this checks is the bytes held (`heldByteCount` is the buffer's length, not its
    /// allocation, so it cannot tell a released allocation from a kept one): after a large frame
    /// only the next frame's prefix is held, and it completes into the right frame.
    @Test func afterALargeFrameOnlyTheNextFramesPrefixIsHeldAndItCompletes() throws {
        let accumulator = FrameAccumulator()
        let big = Data(repeating: 0xAB, count: 5 * 1024 * 1024)
        var stream = WireFraming.frame(big)
        stream.append(contentsOf: [0, 0, 0])  // the start of the next frame's length
        #expect(try accumulator.push(stream) == [big])
        // The frame's 5 MiB are no longer counted, and only the three bytes of the next are held.
        #expect(accumulator.heldByteCount == 3)
        #expect(try accumulator.push(Data([2, 9, 9])) == [Data([9, 9])])
        #expect(accumulator.heldByteCount == 0)
    }

    // MARK: Scaling

    private static func smallFrames(count: Int) -> Data {
        framed((0..<count).map { Data(repeating: UInt8($0 & 0xFF), count: 64) })
    }

    private static func seconds(_ body: () throws -> Void) rethrows -> Double {
        let clock = ContinuousClock()
        let elapsed = try clock.measure(body)
        return Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
    }

    /// 4x the frames must cost about 4x, not 16x. The control is the same push at a quarter of
    /// the size on the same machine, best of three, with a bound far from either answer (4 for
    /// linear, 16 for quadratic) so a loaded machine does not flip it.
    @Test func pushOfManySmallFramesIsLinear() throws {
        let small = Self.smallFrames(count: 16_384)  // 1 MiB of 64-byte frames
        let large = Self.smallFrames(count: 65_536)
        var smallBest = Double.infinity
        var largeBest = Double.infinity
        for _ in 0..<3 {
            let accumulatorA = FrameAccumulator()
            let smallTime = try Self.seconds { _ = try accumulatorA.push(small) }
            let accumulatorB = FrameAccumulator()
            let largeTime = try Self.seconds { _ = try accumulatorB.push(large) }
            smallBest = min(smallBest, smallTime)
            largeBest = min(largeBest, largeTime)
        }
        let floor = max(smallBest, 0.001)
        #expect(largeBest < 10 * floor, "4x the frames took \(largeBest / floor)x as long")
    }

    @Test func manySmallFramesPushFasterThanTheReference() throws {
        let stream = Self.smallFrames(count: 8_192)
        let reference = ReferenceFrameAccumulator()
        let accumulator = FrameAccumulator()
        var expected: [Data] = []
        var actual: [Data] = []
        let before = try Self.seconds { expected = try reference.push(stream) }
        let after = try Self.seconds { actual = try accumulator.push(stream) }
        #expect(actual == expected)
        #expect(actual.count == 8_192)
        #expect(after < before, "new \(after)s, reference \(before)s")
    }

    /// `OPT01B_MEASURE=1 swift test --filter measureOneMiBOfSmallFrames` prints the throughput
    /// of both implementations for 1 MiB of 64-byte frames in one push (a report aid, not a gate).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPT01B_MEASURE"] != nil))
    func measureOneMiBOfSmallFrames() throws {
        let stream = Self.smallFrames(count: 16_384)
        for run in 0..<5 {
            let reference = ReferenceFrameAccumulator()
            let accumulator = FrameAccumulator()
            let before = try Self.seconds { _ = try reference.push(stream) }
            let after = try Self.seconds { _ = try accumulator.push(stream) }
            print("OPT01B run \(run): reference \(before)s, new \(after)s, ratio \(before / after)")
        }
    }
}

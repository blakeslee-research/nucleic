import Foundation
import Testing

@testable import HydrangeaProtocol

@Suite struct CBORTests {

    @Test func mapKeyOrderIsDeterministic() throws {
        // Same logical object, different dict literal order → identical bytes.
        let a: JSONValue = ["z": 1, "a": 2, "m": 3]
        let b: JSONValue = ["a": 2, "m": 3, "z": 1]
        let ea = try CBOREncoder().encode(a)
        let eb = try CBOREncoder().encode(b)
        #expect(ea == eb)
    }

    @Test func framingRejectsOversizeLength() throws {
        let acc = FrameAccumulator(maxFrameSize: 8)
        var bogus = Data([0x00, 0x00, 0x10, 0x00])  // claims 4096 bytes
        bogus.append(Data(repeating: 0, count: 10))
        #expect(throws: FrameAccumulator.FramingError.self) { try acc.push(bogus) }
    }

}

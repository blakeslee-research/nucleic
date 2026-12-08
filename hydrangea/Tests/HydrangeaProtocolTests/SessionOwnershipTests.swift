import Foundation
import Testing

@testable import HydrangeaProtocol

@Suite struct SessionOwnershipTests {
    @Test func higherGenerationWinsRegardlessOfDeviceID() {
        let low = SessionOwnership(ownerDeviceID: "aaa", generation: 2)
        let high = SessionOwnership(ownerDeviceID: "zzz", generation: 3)
        #expect(high.outranks(low))
        #expect(!low.outranks(high))
    }

    @Test func equalGenerationTieGoesToTheLowerDeviceID() {
        let a = SessionOwnership(ownerDeviceID: "aaa", generation: 3)
        let b = SessionOwnership(ownerDeviceID: "bbb", generation: 3)
        #expect(a.outranks(b))
        #expect(!b.outranks(a))
    }

}

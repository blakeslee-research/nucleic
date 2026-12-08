import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

@Suite struct HydrangeaTraceResolverJoinTests {
    @Test func severalNamesForOneAddressAreAmbiguousNewestFirst() {
        var join = HydrangeaTraceResolverJoin()
        join.record(.init(qname: "a.cdn.test", addresses: ["1.1.1.1"], ttlSeconds: 60), sourceSeq: 1, atMs: 0)
        join.record(.init(qname: "b.cdn.test", addresses: ["1.1.1.1"], ttlSeconds: 60), sourceSeq: 2, atMs: 10)
        let j = join.join(address: "1.1.1.1", sourceSeq: 3, atMs: 20)
        #expect(j == .init(hostname: "b.cdn.test", basis: .ambiguous, candidates: ["b.cdn.test", "a.cdn.test"]))
    }

}

import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

@Suite struct HydrangeaTraceResolverJoinTests {
    @Test func oneNameIsAnExactAnswer() {
        var join = HydrangeaTraceResolverJoin()
        join.record(.init(qname: "Example.com.", addresses: ["93.184.216.34"], ttlSeconds: 60), sourceSeq: 1, atMs: 0)
        let j = join.join(address: "93.184.216.34", sourceSeq: 2, atMs: 1_000)
        #expect(j == .init(hostname: "example.com", basis: .exactAnswer, candidates: nil))
    }

    @Test func severalNamesForOneAddressAreAmbiguousNewestFirst() {
        var join = HydrangeaTraceResolverJoin()
        join.record(.init(qname: "a.cdn.test", addresses: ["1.1.1.1"], ttlSeconds: 60), sourceSeq: 1, atMs: 0)
        join.record(.init(qname: "b.cdn.test", addresses: ["1.1.1.1"], ttlSeconds: 60), sourceSeq: 2, atMs: 10)
        let j = join.join(address: "1.1.1.1", sourceSeq: 3, atMs: 20)
        #expect(j == .init(hostname: "b.cdn.test", basis: .ambiguous, candidates: ["b.cdn.test", "a.cdn.test"]))
    }

    @Test func pastTheTTLButRetainedIsStaleAndPastRetentionIsNone() {
        var join = HydrangeaTraceResolverJoin()
        join.record(.init(qname: "short.test", addresses: ["2.2.2.2"], ttlSeconds: 5), sourceSeq: 1, atMs: 0)
        #expect(join.join(address: "2.2.2.2", sourceSeq: 2, atMs: 6_000).basis == .stale)
        #expect(join.join(address: "2.2.2.2", sourceSeq: 3, atMs: 600_000).basis == .stale)
        #expect(join.join(address: "2.2.2.2", sourceSeq: 4, atMs: 600_001) == .init(hostname: nil, basis: .none, candidates: nil))
        #expect(join.addressCount == 0)
    }

    @Test func noAnswerIsNone() {
        var join = HydrangeaTraceResolverJoin()
        #expect(join.join(address: "9.9.9.9", sourceSeq: 1, atMs: 0).basis == .none)
    }

    @Test func aCNAMEChainNamesTheAddressByTheQueriedName() {
        var join = HydrangeaTraceResolverJoin()
        join.record(
            .init(qname: "www.example.org", cnameChain: ["edge.example.net", "e1.cdn.test"],
                  addresses: ["3.3.3.3", "2001:DB8::1"], ttlSeconds: 300),
            sourceSeq: 1, atMs: 0)
        #expect(join.join(address: "3.3.3.3", sourceSeq: 2, atMs: 1).hostname == "www.example.org")
        #expect(join.join(address: "2001:db8::1", sourceSeq: 3, atMs: 1).basis == .exactAnswer)
    }

    @Test func onlyAnAnswerEarlierOnTheStreamCanNameAConnect() {
        var join = HydrangeaTraceResolverJoin()
        join.record(.init(qname: "later.test", addresses: ["4.4.4.4"], ttlSeconds: 60), sourceSeq: 10, atMs: 0)
        #expect(join.join(address: "4.4.4.4", sourceSeq: 9, atMs: 0).basis == .none)
        #expect(join.join(address: "4.4.4.4", sourceSeq: 11, atMs: 0).basis == .exactAnswer)
    }

    @Test func theTableEvictsTheOldestAddressAt4096() {
        var join = HydrangeaTraceResolverJoin()
        for n in 0..<HydrangeaTraceResolverJoin.maxAddresses {
            join.record(
                .init(qname: "h\(n).test", addresses: ["10.0.\(n / 256).\(n % 256)"], ttlSeconds: 60),
                sourceSeq: UInt64(n + 1), atMs: 0)
        }
        #expect(join.addressCount == 4_096)
        join.record(.init(qname: "new.test", addresses: ["11.0.0.1"], ttlSeconds: 60), sourceSeq: 5_000, atMs: 0)
        #expect(join.addressCount == 4_096)
        #expect(join.join(address: "10.0.0.0", sourceSeq: 6_000, atMs: 0).basis == .none)
        #expect(join.join(address: "10.0.0.1", sourceSeq: 6_000, atMs: 0).basis == .exactAnswer)
        #expect(join.join(address: "11.0.0.1", sourceSeq: 6_000, atMs: 0).basis == .exactAnswer)
    }

    @Test func anAnswerNoConnectUsedBecomesANameResolution() {
        var join = HydrangeaTraceResolverJoin()
        join.record(.init(qname: "used.test", addresses: ["5.5.5.5"], ttlSeconds: 60), sourceSeq: 1, atMs: 0)
        join.record(.init(qname: "exfil.test", addresses: [], ttlSeconds: 0, rcode: 3), sourceSeq: 2, atMs: 0)
        _ = join.join(address: "5.5.5.5", sourceSeq: 3, atMs: 100)
        #expect(join.drainUnused(nowMs: 29_999).isEmpty)
        #expect(join.drainUnused(nowMs: 30_000) == [HydrangeaTraceNameResolution(qname: "exfil.test", answers: [], rcode: 3)])
        #expect(join.drainUnused(nowMs: 60_000).isEmpty)
    }
}

import Foundation
import Testing

@testable import HydrangeaProtocol

@Suite struct CastWireTests {

    private let cast = WireCast(
        originHostID: String(repeating: "ab", count: 32), channel: "activity", castSeq: 7,
        mode: .stream, key: nil, typeID: "nucleic.feed.event.v1",
        payload: Data([0x01, 0x02, 0x03]), deleted: false,
        sentAt: Date(timeIntervalSince1970: 1_700_000_000))

    @Test func castLedgerDedupsCompactsAndCursors() {
        let origin = String(repeating: "aa", count: 32)
        func cast(_ seq: UInt64, channel: String = "activity", key: String? = nil, mode: CastMode = .stream) -> WireCast {
            WireCast(
                originHostID: origin, channel: channel, castSeq: seq, mode: mode, key: key,
                typeID: "t", payload: Data(), sentAt: Date(timeIntervalSince1970: Double(seq)))
        }
        var ledger = CastLedger()
        // Fresh casts apply once; a duplicate identity (same cast via a second Mac) is dropped.
        #expect(ledger.apply([cast(1), cast(2)]).count == 2)
        #expect(ledger.apply([cast(2)]).isEmpty)
        #expect(ledger.cursors == [CastCursor(originHostID: origin, channel: "activity", afterSeq: 2)])
        // State channels compact to latest-per-key.
        ledger.apply([
            cast(1, channel: "runner.presence", key: "h1", mode: .state),
            cast(2, channel: "runner.presence", key: "h1", mode: .state),
        ])
        #expect(ledger.casts(channel: "runner.presence").map(\.castSeq) == [2])
        // A reset catch-up replaces the (origin, channel) wholesale.
        ledger.applyCatchUp(CastCatchUp(
            originHostID: origin, channel: "activity", mode: .stream, batchIndex: 0,
            casts: [cast(9)], complete: true, tipSeq: 9, reset: true))
        #expect(ledger.casts(channel: "activity").map(\.castSeq) == [9])
    }

}

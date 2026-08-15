import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaTransfer

@Suite struct HydrangeaTransferDTOCodingTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func sessionTransferLockHasPinnedStableJSONKeys() throws {
        let lock = SessionTransferLock(
            transferID: "x", sessionID: SessionID(rawValue: "s"), direction: .outbound,
            peerDeviceID: "peer", state: .streaming, createdAt: now, updatedAt: now)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let json = String(decoding: try encoder.encode(lock), as: UTF8.self)
        #expect(json == #"{"createdAt":"2023-11-14T22:13:20Z","direction":"outbound","peerDeviceID":"peer","sessionID":"s","state":"streaming","transferID":"x","updatedAt":"2023-11-14T22:13:20Z"}"#)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(SessionTransferLock.self, from: Data(json.utf8)) == lock)
    }

    @Test func claimSnapshotCanonicalizesSessionIDsAndPinsKeys() throws {
        let snapshot = HydrangeaTransferClaimSnapshot(
            sessionIDs: [SessionID(rawValue: "z"), SessionID(rawValue: "a")], revision: 7)
        #expect(snapshot.sessionIDs.map(\.rawValue) == ["a", "z"])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(snapshot), as: UTF8.self)
        #expect(json == #"{"revision":7,"sessionIDs":["a","z"]}"#)
        #expect(try JSONDecoder().decode(
            HydrangeaTransferClaimSnapshot.self, from: Data(json.utf8)) == snapshot)
    }

    @Test func sourceReleaseOutcomesHaveThreeDistinctPinnedTags() throws {
        let outcomes: [TransferSourceReleaseOutcome] = [
            .restore(TransferSourceRestore(failureCode: "rejected", message: "try again")),
            .finalize(TransferSourceFinalize(
                destinationDeviceID: "peer", tombstonedAt: now, confirmedAt: now)),
            .committedButUnconfirmed(TransferSourceCommittedButUnconfirmed(
                destinationDeviceID: "peer", tombstonedAt: now, lastFailure: "offline")),
        ]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try outcomes.map { String(decoding: try encoder.encode($0), as: UTF8.self) }

        #expect(encoded[0] == #"{"kind":"restore","restore":{"failureCode":"rejected","message":"try again"}}"#)
        #expect(encoded[1] == #"{"finalize":{"confirmedAt":"2023-11-14T22:13:20Z","destinationDeviceID":"peer","tombstonedAt":"2023-11-14T22:13:20Z"},"kind":"finalize"}"#)
        #expect(encoded[2] == #"{"committedButUnconfirmed":{"destinationDeviceID":"peer","lastFailure":"offline","tombstonedAt":"2023-11-14T22:13:20Z"},"kind":"committedButUnconfirmed"}"#)

        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        for (json, outcome) in zip(encoded, outcomes) {
            #expect(try decoder.decode(
                TransferSourceReleaseOutcome.self, from: Data(json.utf8)) == outcome)
        }
    }
}

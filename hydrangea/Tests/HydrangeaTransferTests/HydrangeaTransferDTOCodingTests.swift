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

    @Test func transferRequestEvacuationIsAdditiveAndOmittedWhenNil() throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let plain = TransferRequest(sessionID: SessionID(rawValue: "s"), destinationDeviceID: "peer")
        let plainJSON = String(decoding: try encoder.encode(plain), as: UTF8.self)
        #expect(plainJSON == #"{"destinationDeviceID":"peer","sessionID":"s"}"#)
        #expect(try JSONDecoder().decode(TransferRequest.self, from: Data(plainJSON.utf8)) == plain)

        let context = HydrangeaEvacuationContext(
            evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"),
            reason: HydrangeaDepartureReason(rawValue: "userRequested"), sourceHostName: "Laptop")
        let moving = TransferRequest(
            sessionID: SessionID(rawValue: "s"), destinationDeviceID: "peer", evacuation: context)
        let movingJSON = String(decoding: try encoder.encode(moving), as: UTF8.self)
        #expect(movingJSON == #"{"destinationDeviceID":"peer","evacuation":{"continuation":false,"evacuationID":"evac-1","interruptedTurn":false,"reason":"userRequested","sourceHostName":"Laptop"},"sessionID":"s"}"#)
        #expect(try JSONDecoder().decode(TransferRequest.self, from: Data(movingJSON.utf8)) == moving)

        let malformed = #"{"destinationDeviceID":"peer","evacuation":{"evacuationID":3},"sessionID":"s"}"#
        #expect(try JSONDecoder().decode(TransferRequest.self, from: Data(malformed.utf8)) == plain)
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

    @Test func offerTraceHeadIsAdditiveAndOmittedWhenNil() throws {
        let offer = TransferOffer(
            transferID: "t", record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s"), backend: .claudeCode, backendSessionID: nil,
                title: "Old", branch: "nucleic/old", baseSHA: "base", model: nil, effort: nil,
                lastSeq: 0, createdAt: now),
            project: ProjectDescriptor(
                projectID: ProjectID(rawValue: "p"), name: "p", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let bytes = try encoder.encode(offer)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("traceHead"))
        // An offer from a build that predates the field decodes, and re-encodes to the same bytes.
        let decoded = try decoder.decode(TransferOffer.self, from: bytes)
        #expect(decoded == offer && decoded.traceHead == nil)
        #expect(try encoder.encode(decoded) == bytes)
    }
}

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

}

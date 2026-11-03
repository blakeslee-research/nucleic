import Foundation
import Testing
@testable import HydrangeaProtocol

/// B9 W1 (hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md §3.5): the `mirror` follow role and
/// the `canServeLaneMirrors` host bit are additive. The role is a raw string that round-trips in
/// both dialects and both codecs; a role this build does not know still decodes as itself and is
/// served as `.follower`, which is how an older owner reads `mirror` (and answers
/// `notDesignated`); the bit is omitted until set, so no existing Welcome changes a byte.
@Suite struct LaneMessagesMirrorRoleTests {
    private static let sid = SessionID(rawValue: "session-1")

    private func roundTrips<T: Codable & Equatable>(_ value: T) throws {
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(try ProtocolJSON.decode(
                T.self, from: ProtocolJSON.encode(value, wireDialect: wireDialect)) == value)
            #expect(try CBORDecoder().decode(
                T.self, from: CBOREncoder(wireDialect: wireDialect).encode(value)) == value)
        }
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try ProtocolJSON.encode(value), as: UTF8.self)
    }

    @Test func theMirrorRoleIsKnownAndRoundTripsAsItsRawValue() throws {
        #expect(LaneFollowRole.mirror.rawValue == "mirror")
        #expect(LaneFollowRole.known.contains(.mirror))
        #expect(LaneFollowRole.mirror.effective == .mirror)
        let request = LaneFollowRequest(
            subject: .session(sessionID: Self.sid), role: .mirror, ownerGeneration: 3,
            cursor: LaneCursor(epoch: 7, opSeq: 11))
        try roundTrips(request)
        try roundTrips(ClientMsg.laneFollow(request))
        try roundTrips(ClientMsg.laneFollow(LaneFollowRequest(
            subject: .session(sessionID: Self.sid), role: .mirror, stop: true)))
        let text = try json(request)
        #expect(text.contains(#""role":"mirror""#))
        // A mirror asks for nothing a standby takes.
        for key in ["transcript", "wantsCheckpoints"] { #expect(!text.contains(key), "\(key) in \(text)") }
        let decoded = try ProtocolJSON.decode(LaneFollowRequest.self, from: Data(#"""
            {"subject":{"kind":"session","sessionID":"session-1"},"role":"mirror"}
            """#.utf8))
        #expect(decoded.role == .mirror)
        #expect(decoded.role.effective == .mirror)
    }

    @Test func anUnknownRoleStillDecodesAsItselfAndIsServedAsAFollower() throws {
        let request = try ProtocolJSON.decode(LaneFollowRequest.self, from: Data(#"""
            {"subject":{"kind":"session","sessionID":"session-1"},"role":"mirror-v2"}
            """#.utf8))
        #expect(request.role.rawValue == "mirror-v2")
        #expect(request.role != .mirror)
        #expect(request.role.effective == .follower)
        // It goes back out as it came in, so a relay of it loses nothing.
        try roundTrips(request)
        #expect(try json(request).contains(#""role":"mirror-v2""#))
        let cbor = try CBORDecoder().decode(
            LaneFollowRequest.self, from: CBOREncoder(wireDialect: .v2).encode(request))
        #expect(cbor.role.rawValue == "mirror-v2")
    }

    @Test func canServeLaneMirrorsIsOmittedUntilSetAndRoundTrips() throws {
        let off = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [], canFollowLanes: true)
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(!String(decoding: try ProtocolJSON.encode(off, wireDialect: wireDialect), as: UTF8.self)
                .contains("canServeLaneMirrors"))
        }
        #expect(try !ProtocolJSON.decode(WireCapabilities.self, from: ProtocolJSON.encode(off))
            .canServeLaneMirrors)
        let on = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canFollowLanes: true,
            canServeLaneMirrors: true)
        try roundTrips(on)
        #expect(try json(on).contains(#""canServeLaneMirrors":true"#))
        #expect(try ProtocolJSON.decode(WireCapabilities.self, from: ProtocolJSON.encode(on))
            .canServeLaneMirrors)
        #expect(on != off)
        // An older host's Welcome, without the key, reads as not serving mirrors.
        let older = try ProtocolJSON.decode(WireCapabilities.self, from: Data(#"""
            {"canModifyToolInput":false,"allowAlwaysScopes":[],"canFollowLanes":true}
            """#.utf8))
        #expect(older.canFollowLanes && !older.canServeLaneMirrors)
    }
}

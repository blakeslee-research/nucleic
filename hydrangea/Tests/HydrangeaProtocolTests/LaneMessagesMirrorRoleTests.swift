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

/// B9 W4 (owner decision 2026-11-08): the in-place role switch is a new client vector,
/// `laneRoleSwitch`, gated by the additive `canSwitchLaneRoles` host bit. It round-trips in both
/// dialects and both codecs, alone and inside `ClientMsg`, omits what is nil, and the bit is off
/// the wire until set.
@Suite struct LaneRoleSwitchMessageTests {
    private static let sid = SessionID(rawValue: "session-1")

    private func roundTrips<T: Codable & Equatable>(_ value: T) throws {
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(try ProtocolJSON.decode(
                T.self, from: ProtocolJSON.encode(value, wireDialect: wireDialect)) == value)
            #expect(try CBORDecoder().decode(
                T.self, from: CBOREncoder(wireDialect: wireDialect).encode(value)) == value)
        }
    }

    @Test func theRoleSwitchRoundTripsAloneAndAsAClientMessage() throws {
        let full = LaneRoleSwitch(
            sessionID: Self.sid, previousRole: .mirror, role: .standby,
            cursor: LaneCursor(epoch: 3, opSeq: 41), deviceID: "device-1", ownerGeneration: 2)
        try roundTrips(full)
        try roundTrips(ClientMsg.laneRoleSwitch(full))
        #expect(full.subject == .session(sessionID: Self.sid))
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(ProtocolJSON.tag(of: ClientMsg.laneRoleSwitch(full), wireDialect: wireDialect)
                == "laneRoleSwitch")
        }

        // No cursor and no generation: both keys are left out, and it decodes back as nil.
        let bare = LaneRoleSwitch(
            sessionID: Self.sid, previousRole: .standby, role: .mirror, cursor: nil,
            deviceID: "device-2")
        try roundTrips(bare)
        let json = String(decoding: try ProtocolJSON.encode(bare), as: UTF8.self)
        #expect(!json.contains("cursor") && !json.contains("ownerGeneration"))
        #expect(json.contains(#""previousRole":"standby""#) && json.contains(#""role":"mirror""#))

        // A role this build does not know decodes as itself.
        let newer = try ProtocolJSON.decode(LaneRoleSwitch.self, from: Data(#"""
            {"sessionID":"session-1","previousRole":"mirror","role":"observer","deviceID":"d"}
            """#.utf8))
        #expect(newer.role.rawValue == "observer" && newer.role.effective == .follower)
    }

    @Test func theSwitchBitIsAdditiveAndOffTheWireUntilSet() throws {
        let off = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [])
        #expect(!off.canSwitchLaneRoles)
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(!String(decoding: try ProtocolJSON.encode(off, wireDialect: wireDialect), as: UTF8.self)
                .contains("canSwitchLaneRoles"))
        }
        let on = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canFollowLanes: true,
            canServeLaneMirrors: true, canSwitchLaneRoles: true)
        try roundTrips(on)
        #expect(try ProtocolJSON.decode(WireCapabilities.self, from: ProtocolJSON.encode(on))
            .canSwitchLaneRoles)
        let older = try ProtocolJSON.decode(WireCapabilities.self, from: Data(#"""
            {"canModifyToolInput":false,"allowAlwaysScopes":[],"canFollowLanes":true,"canServeLaneMirrors":true}
            """#.utf8))
        #expect(older.canServeLaneMirrors && !older.canSwitchLaneRoles)
    }
}

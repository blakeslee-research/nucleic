import Foundation
import Testing

@testable import HydrangeaProtocol

/// T3 (tenancy plan §7.1, owner decision s): `canEnforceGuests` rides both capability structs,
/// encoded only when true, so every existing `Hello` and `Welcome` stays byte-identical and a frame
/// from an older build reads false. The shape of T2's `canHoldGuestsEncodedOnlyWhenTrue`; kept in
/// its own file so the next bit on these structs (vault V2) copies it.
@Suite struct CanEnforceGuestsCodingTests {
    private static let key = "canEnforceGuests"

    private static func mapKeys(_ data: Data) throws -> [String] {
        guard case .map(let pairs) = try CBORValue.parse(Array(data)) else { return [] }
        return pairs.compactMap { pair in
            if case .text(let key) = pair.0 { return key }
            return nil
        }
    }

    private static func removingKey(_ key: String, from data: Data) throws -> Data {
        guard case .map(let pairs) = try CBORValue.parse(Array(data)) else { return data }
        return Data(CBORValue.map(pairs.filter { $0.0 != .text(key) }).serialized())
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func wireCapabilitiesEncodesTheBitOnlyWhenTrue(_ dialect: HydrangeaWireDialect) throws {
        let encoder = CBOREncoder(wireDialect: dialect)
        let off = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
            canHoldGuests: true)
        let on = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
            canHoldGuests: true, canEnforceGuests: true)
        let offBytes = try encoder.encode(off)
        let onBytes = try encoder.encode(on)

        #expect(try !Self.mapKeys(offBytes).contains(Self.key))
        #expect(try Self.mapKeys(onBytes).contains(Self.key))
        // Removing the key gives exactly the bytes of the false value: nothing else moved.
        #expect(try Self.removingKey(Self.key, from: onBytes) == offBytes)
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: onBytes).canEnforceGuests)
        #expect(try !CBORDecoder().decode(WireCapabilities.self, from: offBytes).canEnforceGuests)
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: onBytes) == on)
        // No assertion on the key's position in the bytes: the encoder sorts map keys by their encoded
        // bytes (`CBORValue.serialized`), so wire order is not source order. "Last" (vault V2 appends
        // after it) is a source-order rule for the five places of §7.1.3, not a wire property.
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func wireClientCapabilitiesEncodesTheBitOnlyWhenTrue(_ dialect: HydrangeaWireDialect) throws {
        let encoder = CBOREncoder(wireDialect: dialect)
        let off = WireClientCapabilities(mesh: 1, canHost: true, canSyncRoster: true, canHoldGuests: true)
        let on = WireClientCapabilities(
            mesh: 1, canHost: true, canSyncRoster: true, canHoldGuests: true, canEnforceGuests: true)
        let offBytes = try encoder.encode(off)
        let onBytes = try encoder.encode(on)

        #expect(try !Self.mapKeys(offBytes).contains(Self.key))
        #expect(try Self.mapKeys(onBytes).contains(Self.key))
        #expect(try Self.removingKey(Self.key, from: onBytes) == offBytes)
        #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: onBytes).canEnforceGuests)
        #expect(try !CBORDecoder().decode(WireClientCapabilities.self, from: offBytes).canEnforceGuests)
        #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: onBytes) == on)
    }

    /// The memberwise default is false, so every construction site that does not name the bit (the
    /// iOS client, `nucleic-smoke`, older call sites) stays honest without being touched.
    @Test func memberwiseDefaultIsFalse() {
        #expect(!WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: []).canEnforceGuests)
        #expect(!WireClientCapabilities().canEnforceGuests)
    }

    /// A frame from a build before T3 (here, a 1042 Mac: `canHoldGuests` set, no `canEnforceGuests`
    /// key at all) decodes false on both structs, and so does a frame from before T2.
    @Test func olderFramesDecodeFalse() throws {
        for dialect in HydrangeaWireDialect.allCases {
            let encoder = CBOREncoder(wireDialect: dialect)
            let host1042 = try encoder.encode(WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [], canSyncRoster: true,
                canHoldGuests: true))
            let hostPreT2 = try encoder.encode(WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [], canSyncRoster: true))
            let decodedHost1042 = try CBORDecoder().decode(WireCapabilities.self, from: host1042)
            #expect(decodedHost1042.canHoldGuests)
            #expect(!decodedHost1042.canEnforceGuests)
            #expect(try !CBORDecoder().decode(WireCapabilities.self, from: hostPreT2).canEnforceGuests)

            let client1042 = try encoder.encode(WireClientCapabilities(
                mesh: 1, canHost: true, canSyncRoster: true, canHoldGuests: true))
            let decodedClient1042 = try CBORDecoder().decode(WireClientCapabilities.self, from: client1042)
            #expect(decodedClient1042.canHoldGuests)
            #expect(!decodedClient1042.canEnforceGuests)
        }
    }
}

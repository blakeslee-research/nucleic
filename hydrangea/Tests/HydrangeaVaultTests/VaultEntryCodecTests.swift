import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

@Suite("Vault entry model and codec")
struct VaultEntryCodecTests {
    // MARK: Round trips

    @Test("unknown kind and unknown fields round-trip")
    func unknownKindAndFields() throws {
        let kindData = Data(VaultTestData.unknownKindJSON.utf8)
        let kindEntry = try #require(try? VaultEntryCodec.decode(kindData))
        #expect(kindEntry.kind.rawValue == "fixtureFutureKind")
        #expect(!kindEntry.kind.isKnown)
        #expect(vaultCanonical(kindEntry) == kindData)

        let fieldData = Data(VaultTestData.unknownFieldJSON.utf8)
        var fieldEntry = try #require(try? VaultEntryCodec.decode(fieldData))
        #expect(fieldEntry.hasUnknownFields)
        #expect(fieldEntry.unknownFieldNames == ["fixtureFutureList", "fixtureFutureObject"])
        #expect(vaultCanonical(fieldEntry) == fieldData)

        // A read-modify-write keeps them, the large integer included.
        fieldEntry.version += 1
        fieldEntry.label = "Fixture unknown field, edited"
        let edited = vaultCanonical(fieldEntry)
        let text = String(decoding: edited, as: UTF8.self)
        #expect(text.contains(#""fixtureFutureObject":{"big":9007199254740993,"nested":{"flag":false,"name":"fixture"}}"#))
        #expect(text.contains(#""fixtureFutureList":["alpha",2,0.5,true,null]"#))
        let reread = try #require(try? VaultEntryCodec.decode(edited))
        #expect(reread == fieldEntry)

        // The signing payload covers them too.
        let payload = try VaultEntryCodec.signingPayload(fieldEntry)
        #expect(String(decoding: payload, as: UTF8.self).contains("fixtureFutureObject"))
    }

    @Test("canonical encoding is deterministic regardless of delivery order")
    func canonicalOrder() {
        var sorted = VaultTestData.webLogin()
        sorted.delivery = [
            VaultDelivery(deviceID: "device-a"), VaultDelivery(deviceID: "device-b", autoAccept: true),
            VaultDelivery(deviceID: "device-c"),
        ]
        sorted.ssoOrigins = ["a.example.com", "b.example.com", "c.example.com"]
        var shuffled = sorted
        shuffled.delivery = [sorted.delivery[2], sorted.delivery[0], sorted.delivery[1]]
        shuffled.ssoOrigins = ["c.example.com", "a.example.com", "b.example.com"]
        #expect(vaultCanonical(sorted) == vaultCanonical(shuffled))

        let text = String(decoding: vaultCanonical(shuffled), as: UTF8.self)
        #expect(text.contains(#""ssoOrigins":["a.example.com","b.example.com","c.example.com"]"#))
        let a = text.range(of: #""deviceID":"device-a""#)!.lowerBound
        let b = text.range(of: #""deviceID":"device-b""#)!.lowerBound
        let c = text.range(of: #""deviceID":"device-c""#)!.lowerBound
        #expect(a < b && b < c)

        // Bindings keep the order given: it is the user's preference order.
        var swapped = sorted
        swapped.bindings.reverse()
        #expect(vaultCanonical(swapped) != vaultCanonical(sorted))
    }

    @Test("signing payload excludes authoredBy")
    func signingPayload() throws {
        let entry = VaultTestData.webLogin()
        #expect(entry.authoredBy != nil)
        let payload = try VaultEntryCodec.signingPayload(entry)
        let object = vaultJSONObject(payload)
        #expect(object["authoredBy"] == nil)
        #expect(Set(object.keys) == VaultEntryField.names.subtracting(["totp", "authoredBy"]))

        var unsigned = entry
        unsigned.authoredBy = nil
        #expect(payload == vaultCanonical(unsigned))

        var resigned = entry
        resigned.authoredBy = VaultAuthorship(deviceID: "device-other", signature: Data([1, 2, 3]))
        #expect(try VaultEntryCodec.signingPayload(resigned) == payload)
        #expect(vaultCanonical(resigned) != vaultCanonical(entry))
    }

    // MARK: Wire form details

    @Test("the secret is exactly one key out of password, token and value")
    func secretShape() {
        for field in VaultSecret.Field.allCases {
            var entry = VaultTestData.minimal()
            entry.secret = VaultSecret(field: field, value: "fixture-\(field.rawValue)")
            let object = vaultJSONObject(vaultCanonical(entry))
            #expect(object["secret"] == .object([field.rawValue: .string("fixture-\(field.rawValue)")]))
            #expect(try! VaultEntryCodec.decode(vaultCanonical(entry)) == entry)
        }

        let base = vaultJSONObject(vaultCanonical(VaultTestData.minimal()))
        let invalid: [JSONValue] = [
            .object([:]),
            .object(["password": "a", "token": "b"]),
            .object(["pin": "1234"]),
            .object(["value": "a", "note": "b"]),
            .string("bare"),
        ]
        for secret in invalid {
            var object = base
            object["secret"] = secret
            let error = vaultDecodingError(vaultJSONData(object))
            #expect(error != nil)
            #expect(error?.path == "secret")
        }
    }

    // MARK: Metadata

    @Test("metadata decode never builds secret values")
    func metadataSkipsSecrets() throws {
        let entry = VaultTestData.webLogin()
        var object = vaultJSONObject(vaultCanonical(entry))
        // Values a full decode would refuse: if metadata decoding touched them, it would throw.
        object["secret"] = 42
        object["totp"] = "not a totp object"
        object["history"] = .object(["not": "an array"])
        let poisoned = vaultJSONData(object)
        #expect(vaultDecodingError(poisoned) != nil)

        let metadata = try VaultEntryCodec.decodeMetadata(poisoned)
        #expect(metadata.id == entry.id)
        #expect(metadata.version == entry.version)
        #expect(metadata.label == entry.label)
        #expect(metadata.username == entry.username)
        #expect(metadata.kind == entry.kind)
        #expect(metadata.bindings == entry.bindings)
        #expect(metadata.grant == entry.grant)
        #expect(metadata.limits == entry.limits)
        #expect(metadata.grantLease == entry.grantLease)
        #expect(metadata.authoredBy == entry.authoredBy)
        #expect(metadata.hasTOTP)

        // A null or absent totp is "no TOTP"; a missing secret is still a broken record.
        object["totp"] = .null
        #expect(try VaultEntryCodec.decodeMetadata(vaultJSONData(object)).hasTOTP == false)
        object["totp"] = nil
        #expect(try VaultEntryCodec.decodeMetadata(vaultJSONData(object)).hasTOTP == false)
        object["secret"] = nil
        #expect(throws: VaultEntryDecodingError(reason: .missingField, path: "secret")) {
            try VaultEntryCodec.decodeMetadata(vaultJSONData(object))
        }
    }

    // MARK: Validation

    // MARK: Storage names

}

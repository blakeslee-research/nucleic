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

    @Test("an unknown field never shadows a known one")
    func unknownFieldsAreOnlyUnknown() throws {
        let entry = try #require(try? VaultEntryCodec.decode(Data(VaultTestData.unknownFieldJSON.utf8)))
        #expect(!entry.unknownFieldNames.contains { VaultEntryField.names.contains($0) })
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

    @Test("canonical encoding writes the documented key set")
    func keySet() {
        let full = vaultJSONObject(vaultCanonical(VaultTestData.webLogin()))
        #expect(Set(full.keys) == VaultEntryField.names.subtracting(["totp"]))
        let minimal = vaultJSONObject(vaultCanonical(VaultTestData.minimal()))
        #expect(
            Set(minimal.keys) == VaultEntryField.names.subtracting([
                "totp", "username", "grantLease", "authoredBy",
            ]))
        #expect(minimal["id"]?.stringValue == "0b5e3c2a-7d41-4f6e-9a10-000000000007")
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

    @Test("ids are lowercase in JSON and an uppercase id is refused")
    func lowercaseIDs() {
        let data = vaultCanonical(VaultTestData.minimal())
        var object = vaultJSONObject(data)
        #expect(object["id"]?.stringValue == "0b5e3c2a-7d41-4f6e-9a10-000000000007")
        object["id"] = .string("0B5E3C2A-7D41-4F6E-9A10-000000000007")
        #expect(vaultDecodingError(vaultJSONData(object)) == VaultEntryDecodingError(reason: .invalidValue, path: "id"))
    }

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

    @Test("missing defaults decode, required fields are required")
    func lenientDefaults() throws {
        var object = vaultJSONObject(vaultCanonical(VaultTestData.minimal()))
        for name in ["bindings", "ssoOrigins", "delivery", "history", "limits", "revealUsername"] {
            object[name] = nil
        }
        let entry = try #require(try? VaultEntryCodec.decode(vaultJSONData(object)))
        #expect(entry == VaultTestData.minimal())
        #expect(entry.limits == VaultLimits(perHour: 6, perDay: 30, window: nil, notAfter: nil, concurrent: 1))

        for name in ["id", "version", "clock", "lineage", "label", "kind", "secret", "grant"] {
            var missing = vaultJSONObject(vaultCanonical(VaultTestData.minimal()))
            missing[name] = nil
            #expect(
                vaultDecodingError(vaultJSONData(missing))
                    == VaultEntryDecodingError(reason: .missingField, path: name))
        }
    }

    @Test("decode errors carry a reason and a schema path")
    func decodeErrors() {
        #expect(vaultDecodingError(Data("not json".utf8)) == VaultEntryDecodingError(reason: .notJSON))

        var object = vaultJSONObject(vaultCanonical(VaultTestData.webLogin()))
        var grant = object["grant"]!.objectValue!
        grant["mode"] = "sometimes"
        object["grant"] = .object(grant)
        #expect(
            vaultDecodingError(vaultJSONData(object))
                == VaultEntryDecodingError(reason: .invalidValue, path: "grant.mode"))

        object = vaultJSONObject(vaultCanonical(VaultTestData.webLogin()))
        object["version"] = "three"
        #expect(
            vaultDecodingError(vaultJSONData(object))
                == VaultEntryDecodingError(reason: .wrongType, path: "version"))
    }

    @Test("defaults follow the plan")
    func defaults() {
        let limits = VaultLimits()
        #expect(limits.perHour == 6)
        #expect(limits.perDay == 30)
        #expect(limits.concurrent == 1)
        #expect(limits.window == nil)
        #expect(limits.notAfter == nil)
        let grant = VaultGrant()
        #expect(grant.mode == .perUse)
        #expect(grant.minTier == .B)
        #expect(grant.products == nil)
        #expect(VaultGrant.Tier.A < VaultGrant.Tier.B && VaultGrant.Tier.B < VaultGrant.Tier.C)
        let totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP")
        #expect(totp.algorithm == .sha1 && totp.digits == 6 && totp.period == 30)
    }

    @Test("clocks order by ms, counter, then device")
    func clockOrder() {
        let a = VaultEntryClock(ms: 10, counter: 0, deviceID: "b")
        #expect(a < VaultEntryClock(ms: 11, counter: 0, deviceID: "a"))
        #expect(a < VaultEntryClock(ms: 10, counter: 1, deviceID: "a"))
        #expect(a < VaultEntryClock(ms: 10, counter: 0, deviceID: "c"))
        #expect(!(a < a))
        #expect(a.isWithinBounds(nowMS: 10))
        #expect(!VaultEntryClock(ms: -1, deviceID: "a").isWithinBounds(nowMS: 10))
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

    @Test("decoding with wiping zeroes the caller's buffer")
    func wiping() throws {
        var data = vaultCanonical(VaultTestData.webLogin())
        let count = data.count
        let entry = try VaultEntryCodec.decode(wiping: &data)
        #expect(entry == VaultTestData.webLogin())
        #expect(data.count == count)
        #expect(data.allSatisfy { $0 == 0 })

        var metadataData = vaultCanonical(VaultTestData.webLogin())
        _ = try VaultEntryCodec.decodeMetadata(wiping: &metadataData)
        #expect(metadataData.allSatisfy { $0 == 0 })

        var broken = Data("{\"id\":".utf8)
        #expect(throws: VaultEntryDecodingError.self) { try VaultEntryCodec.decode(wiping: &broken) }
        #expect(broken.allSatisfy { $0 == 0 })
    }

    // MARK: Validation

    @Test("secret over 4 KiB is refused")
    func secretSize() {
        var entry = VaultTestData.minimal()
        entry.secret = .value(String(repeating: "a", count: 4096))
        #expect(vaultValidationError(entry) == nil)

        entry.secret = .value(String(repeating: "a", count: 4097))
        #expect(
            vaultValidationError(entry)
                == VaultEntryValidationError(field: "secret.value", reason: .tooLong, length: 4097))

        // Bytes, not characters: 2,049 two-byte characters are 4,098 bytes.
        entry.secret = .password(String(repeating: "\u{e9}", count: 2049))
        #expect(vaultValidationError(entry)?.length == 4098)

        entry = VaultTestData.webLogin()
        entry.history[0].secret = .password(String(repeating: "b", count: 5000))
        #expect(
            vaultValidationError(entry)
                == VaultEntryValidationError(
                    field: "history[0].secret.value", reason: .tooLong, length: 5000))
    }

    @Test("http binding refused unless allowInsecure")
    func httpBinding() {
        var entry = VaultTestData.minimal()
        entry.kind = .webLogin
        entry.bindings = [.web(VaultWebBinding(scheme: "http", host: "localhost", port: 8080))]
        let error = vaultValidationError(entry)
        #expect(error?.field == "bindings[0]")
        #expect(error?.reason == .invalidBinding)
        #expect(error?.binding == VaultBindingValidationError(field: .scheme, reason: .insecureSchemeNotAllowed))

        entry.bindings = [
            .web(VaultWebBinding(scheme: "http", host: "localhost", port: 8080, allowInsecure: true))
        ]
        #expect(vaultValidationError(entry) == nil)

        // Every web binding is checked, not only the first.
        entry.bindings.append(.web(VaultWebBinding(host: "Example.com")))
        #expect(vaultValidationError(entry)?.field == "bindings[1]")
        #expect(vaultValidationError(entry)?.binding?.reason == .notLowercase)
    }

    @Test("kind-specific presence rules")
    func kindRules() {
        var entry = VaultTestData.minimal()
        entry.kind = .webLogin
        #expect(vaultValidationError(entry) == VaultEntryValidationError(field: "bindings", reason: .requiredForKind))
        entry.bindings = [.appMacOS(bundleID: "com.example.app", teamID: nil)]
        #expect(vaultValidationError(entry)?.reason == .requiredForKind)
        entry.bindings.append(.web(VaultWebBinding(host: "example.com")))
        #expect(vaultValidationError(entry) == nil)

        entry = VaultTestData.minimal()
        entry.kind = .appLogin
        #expect(vaultValidationError(entry) == VaultEntryValidationError(field: "bindings", reason: .requiredForKind))
        entry.bindings = [.appLinux(executable: "/usr/bin/app", atspiName: nil)]
        #expect(vaultValidationError(entry) == nil)

        entry = VaultTestData.minimal()
        entry.kind = .totpSeed
        #expect(vaultValidationError(entry) == VaultEntryValidationError(field: "totp", reason: .requiredForKind))
        entry.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP")
        #expect(vaultValidationError(entry) == nil)

        for kind in [VaultEntryKind.apiToken, .secret, VaultEntryKind(rawValue: "fixtureFutureKind")] {
            entry = VaultTestData.minimal()
            entry.kind = kind
            #expect(vaultValidationError(entry) == nil)
        }
    }

    @Test("limits, windows and other field rules")
    func fieldRules() {
        func error(_ edit: (inout VaultEntry) -> Void) -> VaultEntryValidationError? {
            var entry = VaultTestData.webLogin()
            edit(&entry)
            return vaultValidationError(entry)
        }
        #expect(error { _ in } == nil)
        #expect(error { $0.limits.perHour = -1 } == .init(field: "limits.perHour", reason: .negative))
        #expect(error { $0.limits.perDay = -1 } == .init(field: "limits.perDay", reason: .negative))
        #expect(error { $0.limits.concurrent = -1 } == .init(field: "limits.concurrent", reason: .negative))
        #expect(error { $0.limits.perHour = 0 } == nil)
        #expect(error { $0.limits.window = [] } == .init(field: "limits.window", reason: .empty))
        #expect(
            error { $0.limits.window![0].startMinute = 1080 }
                == .init(field: "limits.window[0]", reason: .emptyWindow))
        #expect(
            error { $0.limits.window![0].weekdays = [0] }
                == .init(field: "limits.window[0].weekdays", reason: .outOfRange))
        #expect(
            error { $0.limits.window![0].weekdays = [1, 1] }
                == .init(field: "limits.window[0].weekdays", reason: .duplicate))
        #expect(
            error { $0.limits.window![0].startMinute = 1440 }
                == .init(field: "limits.window[0].startMinute", reason: .outOfRange))
        #expect(error { $0.limits.window![0].endMinute = 1440 } == nil)
        #expect(
            error { $0.limits.window![0].endMinute = 1441 }
                == .init(field: "limits.window[0].endMinute", reason: .outOfRange))
        #expect(error { $0.limits.window![0].endMinute = 120 } == nil)  // wraps midnight
        #expect(error { $0.limits.window![0].timeZone = "Mars/Olympus_Mons" }?.reason == .invalidTimeZone)
        #expect(error { $0.label = "" } == .init(field: "label", reason: .empty))
        #expect(error { $0.label = String(repeating: "l", count: 257) } == .init(field: "label", reason: .tooLong, length: 257))
        #expect(error { $0.username = "" } == .init(field: "username", reason: .empty))
        #expect(error { $0.history.append($0.history[0]); $0.history.append($0.history[0]) } == .init(field: "history", reason: .tooMany, length: 3))
        #expect(error { $0.delivery.append($0.delivery[0]) } == .init(field: "delivery[2].deviceID", reason: .duplicate))
        #expect(error { $0.ssoOrigins.append($0.ssoOrigins[0]) } == .init(field: "ssoOrigins[2]", reason: .duplicate))
        #expect(error { $0.ssoOrigins = ["has space.example.com"] }?.reason == .invalidCharacter)
        #expect(error { $0.totp = VaultTOTP(seedBase32: "JBSWY3DP-HPK") }?.field == "totp.seedBase32")
        #expect(error { $0.totp = VaultTOTP(seedBase32: "JBSWY3DP==A") }?.reason == .invalidCharacter)
        #expect(error { $0.totp = VaultTOTP(seedBase32: "jbswy3dpehpk3pxp====") } == nil)
        #expect(error { $0.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP", digits: 7) } == .init(field: "totp.digits", reason: .unsupportedValue))
        #expect(error { $0.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP", period: 0) } == .init(field: "totp.period", reason: .outOfRange))
        #expect(error { $0.bindings.append(.appLinux(executable: "usr/bin/app", atspiName: nil)) }?.field == "bindings[2].executable")
        #expect(error { $0.clock.counter = -1 } == .init(field: "clock.counter", reason: .outOfRange))
        #expect(error { $0.grant.devices = [""] } == .init(field: "grant.devices[0]", reason: .empty))
        #expect(error { $0.grantLease?.renewedBy = "" } == .init(field: "grantLease.renewedBy", reason: .empty))
    }

    // MARK: Storage names

    @Test("account names are the prefix plus a lowercase UUID, and parse back strictly")
    func accounts() {
        let id = VaultTestData.uuid(42)
        let account = VaultStorage.account(for: id)
        #expect(VaultStorage.service == "hydrangea.vault")
        #expect(account == "hydrangea.vault.entry.0b5e3c2a-7d41-4f6e-9a10-000000000042")
        #expect(VaultStorage.entryID(fromAccount: account) == id)

        let rejected = [
            "hydrangea.vault.entry.0B5E3C2A-7D41-4F6E-9A10-000000000042",
            "hydrangea.vault.entry.0b5e3c2a-7d41-4f6e-9a10-000000000042 ",
            "hydrangea.vault.entry.0b5e3c2a-7d41-4f6e-9a10-0000000000421",
            "hydrangea.vault.entry.{0b5e3c2a-7d41-4f6e-9a10-000000000042}",
            "hydrangea.vault.entry.0b5e3c2a7d414f6e9a10000000000042",
            "hydrangea.vault.entry.0b5e3c2a-7d41-4f6e-9a10-00000000004g",
            "hydrangea.vault.entry.",
            "hydrangea.vault.local.0b5e3c2a-7d41-4f6e-9a10-000000000042",
            "0b5e3c2a-7d41-4f6e-9a10-000000000042",
            "x.hydrangea.vault.entry.0b5e3c2a-7d41-4f6e-9a10-000000000042",
        ]
        for candidate in rejected {
            #expect(VaultStorage.entryID(fromAccount: candidate) == nil, "accepted \(candidate)")
        }
    }
}

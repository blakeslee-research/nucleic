import CryptoKit
import Foundation
import Testing

@testable import NucleicCore

@Suite struct PushRelayTests {
    @Test func configResolvesFromEnvironment() {
        let config = PushRelayConfig.resolve(
            environment: [
                "NUCLEIC_RELAY_URL": "https://api.nucleic.example",
                "NUCLEIC_RELAY_ADMIN_SECRET": "s3cret",
                "NUCLEIC_APNS_ENV": "production",
            ],
            defaults: UserDefaults(suiteName: "PushRelayTests-empty")!)
        #expect(config?.baseURL.absoluteString == "https://api.nucleic.example")
        #expect(config?.adminSecret == "s3cret")
        #expect(config?.apnsEnv == "production")
    }

    @Test func configDefaultsToSandboxAndRequiresBothParts() {
        let defaults = UserDefaults(suiteName: "PushRelayTests-empty2")!
        // Missing secret → unconfigured (the whole push path stays off).
        #expect(PushRelayConfig.resolve(
            environment: ["NUCLEIC_RELAY_URL": "https://r.example"], defaults: defaults) == nil)
        // Missing URL → unconfigured.
        #expect(PushRelayConfig.resolve(
            environment: ["NUCLEIC_RELAY_ADMIN_SECRET": "x"], defaults: defaults) == nil)
        // Both present → sandbox unless stamped.
        let config = PushRelayConfig.resolve(
            environment: [
                "NUCLEIC_RELAY_URL": "https://r.example",
                "NUCLEIC_RELAY_ADMIN_SECRET": "x",
            ], defaults: defaults)
        #expect(config?.apnsEnv == "sandbox")
    }

    @Test func configFallsBackToDefaults() {
        let defaults = UserDefaults(suiteName: "PushRelayTests-populated")!
        defaults.set("https://d.example", forKey: "NUCLEIC_RELAY_URL")
        defaults.set("from-defaults", forKey: "NUCLEIC_RELAY_ADMIN_SECRET")
        defer {
            defaults.removeObject(forKey: "NUCLEIC_RELAY_URL")
            defaults.removeObject(forKey: "NUCLEIC_RELAY_ADMIN_SECRET")
        }
        let config = PushRelayConfig.resolve(environment: [:], defaults: defaults)
        #expect(config?.baseURL.absoluteString == "https://d.example")
        #expect(config?.adminSecret == "from-defaults")
    }
}

@Suite struct DirectAPNSTests {
    @Test func configResolvesAndDefaultsTopicAndSandbox() {
        let defaults = UserDefaults(suiteName: "DirectAPNSTests-empty")!
        let config = DirectAPNSConfig.resolve(
            environment: [
                "NUCLEIC_APNS_KEY_PATH": "~/keys/AuthKey_ABC123.p8",
                "NUCLEIC_APNS_KEY_ID": "ABC123",
                "NUCLEIC_APNS_TEAM_ID": "L7UDTQ6F5W",
            ], defaults: defaults)
        #expect(config?.keyID == "ABC123")
        #expect(config?.teamID == "L7UDTQ6F5W")
        #expect(config?.topic == "xyz.blakeslee.nucleic-remote")
        #expect(config?.apnsEnv == "sandbox")
        #expect(config?.host == "api.sandbox.push.apple.com")
        // Tilde expands so the sender can read the file directly.
        #expect(config?.keyPath.hasPrefix("/") == true)
        // Missing any required part → the direct path stays off.
        #expect(DirectAPNSConfig.resolve(
            environment: ["NUCLEIC_APNS_KEY_ID": "ABC123"], defaults: defaults) == nil)
    }

    @Test func configProductionSelectsAppleProdHost() {
        let config = DirectAPNSConfig(
            keyPath: "/k.p8", keyID: "K", teamID: "T", topic: "t", apnsEnv: "production")
        #expect(config.host == "api.push.apple.com")
    }

    @Test func providerJWTIsValidES256OverHeaderAndClaims() throws {
        // Sign with a throwaway P-256 key and verify like Apple would.
        let key = P256.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 1_767_322_245)
        let jwt = try #require(DirectAPNSSender.signJWT(
            pem: key.pemRepresentation, keyID: "KEY1", teamID: "TEAM1", now: now))
        let parts = jwt.split(separator: ".")
        #expect(parts.count == 3)

        func decode(_ part: Substring) throws -> Data {
            var s = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while s.count % 4 != 0 { s += "=" }
            return try #require(Data(base64Encoded: s))
        }
        let header = try JSONSerialization.jsonObject(with: decode(parts[0])) as? [String: String]
        #expect(header?["alg"] == "ES256")
        #expect(header?["kid"] == "KEY1")
        let claims = try JSONSerialization.jsonObject(with: decode(parts[1])) as? [String: Any]
        #expect(claims?["iss"] as? String == "TEAM1")
        #expect(claims?["iat"] as? Int == 1_767_322_245)

        let signature = try P256.Signing.ECDSASignature(rawRepresentation: decode(parts[2]))
        let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        #expect(key.publicKey.isValidSignature(signature, for: signingInput))
    }

    @Test func approvalPayloadMatchesTheWorkersContentFreeTickle() throws {
        let payload = try #require(
            try JSONSerialization.jsonObject(with: DirectAPNSSender.approvalPayload()) as? [String: Any])
        let aps = try #require(payload["aps"] as? [String: Any])
        let alert = try #require(aps["alert"] as? [String: String])
        #expect(alert == ["loc-key": "approval.pending"])  // no code, no approval detail
        #expect(aps["sound"] as? String == "default")
        #expect(payload.count == 1)  // nothing rides outside aps
    }

    @Test func badPEMYieldsNoJWT() {
        #expect(DirectAPNSSender.signJWT(pem: "not a key", keyID: "K", teamID: "T", now: Date()) == nil)
    }
}

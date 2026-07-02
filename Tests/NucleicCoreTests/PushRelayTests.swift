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


import Foundation
import Testing

@testable import HydrangeaProtocol

/// The Phase 8 activation switches (runbook §5): the resolver itself, with no process state —
/// every case passes an explicit environment and a private defaults suite.
@Suite struct HydrangeaCutoverSwitchTests {
    private static let onWords = ["on", "1", "true", "yes", "ON", "True"]
    private static let offWords = ["off", "0", "false", "no", "OFF", "No"]

    private func withSuite(_ body: (UserDefaults) throws -> Void) rethrows {
        let name = "hydrangea.cutover.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    /// The structural cutover ships every activation dark: with no setting each one keeps its
    /// pre-cutover behavior.
    @Test func everySwitchDefaultsOff() {
        withSuite { defaults in
            for flag in HydrangeaCutoverSwitch.allCases {
                #expect(flag.defaultEnabled == false)
                #expect(flag.explicitSetting(environment: [:], defaults: defaults) == nil)
                #expect(flag.isEnabled(environment: [:], defaults: defaults) == false)
                #expect(flag.isForcedOff(environment: [:], defaults: defaults) == false)
            }
        }
    }

    /// The spellings are operator-facing (`defaults write`, runner env), so they are pinned.
    @Test func keysAreTheDocumentedSpellings() {
        let env = HydrangeaCutoverSwitch.allCases.map(\.envKey)
        let defaults = HydrangeaCutoverSwitch.allCases.map(\.defaultsKey)
        #expect(env == [
            "NUCLEIC_HYDRANGEA_V2_EMIT", "NUCLEIC_HYDRANGEA_KEYCHAIN_DUAL_WRITE",
            "NUCLEIC_HYDRANGEA_REF_DUAL_WRITE", "NUCLEIC_HYDRANGEA_SCRATCH_INDEX",
        ])
        #expect(defaults == [
            "nucleic.hydrangea.v2Emit", "nucleic.hydrangea.keychainDualWrite",
            "nucleic.hydrangea.refDualWrite", "nucleic.hydrangea.scratchIndexName",
        ])
    }

    @Test func onWordsTurnASwitchOnFromEitherSource() {
        for flag in HydrangeaCutoverSwitch.allCases {
            for word in Self.onWords {
                withSuite { defaults in
                    #expect(flag.isEnabled(environment: [flag.envKey: word], defaults: defaults))
                    defaults.set(word, forKey: flag.defaultsKey)
                    #expect(flag.isEnabled(environment: [:], defaults: defaults))
                    #expect(flag.isForcedOff(environment: [:], defaults: defaults) == false)
                }
            }
        }
    }

    @Test func offWordsForceASwitchOffFromEitherSource() {
        for flag in HydrangeaCutoverSwitch.allCases {
            for word in Self.offWords {
                withSuite { defaults in
                    #expect(!flag.isEnabled(environment: [flag.envKey: word], defaults: defaults))
                    #expect(flag.isForcedOff(environment: [flag.envKey: word], defaults: defaults))
                    defaults.set(word, forKey: flag.defaultsKey)
                    #expect(!flag.isEnabled(environment: [:], defaults: defaults))
                    #expect(flag.isForcedOff(environment: [:], defaults: defaults))
                }
            }
        }
    }

    /// `defaults write <bundle id> <key> -bool YES` stores a number, which reads back as "1".
    @Test func aBooleanDefaultCountsAsAnExplicitSetting() {
        let flag = HydrangeaCutoverSwitch.v2Emit
        withSuite { defaults in
            defaults.set(true, forKey: flag.defaultsKey)
            #expect(flag.isEnabled(environment: [:], defaults: defaults))
            defaults.set(false, forKey: flag.defaultsKey)
            #expect(flag.isForcedOff(environment: [:], defaults: defaults))
        }
    }

    @Test func theEnvironmentWinsOverDefaults() {
        for flag in HydrangeaCutoverSwitch.allCases {
            withSuite { defaults in
                defaults.set("on", forKey: flag.defaultsKey)
                #expect(!flag.isEnabled(environment: [flag.envKey: "off"], defaults: defaults))
                defaults.set("off", forKey: flag.defaultsKey)
                #expect(flag.isEnabled(environment: [flag.envKey: "on"], defaults: defaults))
            }
        }
    }

    /// An unrecognized value is no setting at all: the compiled default applies, and the switch
    /// is not thrown.
    @Test func anUnrecognizedValueLeavesTheDefault() {
        for flag in HydrangeaCutoverSwitch.allCases {
            withSuite { defaults in
                let env = [flag.envKey: "maybe"]
                #expect(flag.explicitSetting(environment: env, defaults: defaults) == nil)
                #expect(flag.isEnabled(environment: env, defaults: defaults) == flag.defaultEnabled)
                #expect(flag.isForcedOff(environment: env, defaults: defaults) == false)
            }
        }
    }

    /// One switch's setting never leaks into another's.
    @Test func switchesAreIndependent() {
        withSuite { defaults in
            let env = [HydrangeaCutoverSwitch.v2Emit.envKey: "on"]
            defaults.set("on", forKey: HydrangeaCutoverSwitch.refDualWrite.defaultsKey)
            #expect(HydrangeaCutoverSwitch.v2Emit.isEnabled(environment: env, defaults: defaults))
            #expect(HydrangeaCutoverSwitch.refDualWrite.isEnabled(environment: env, defaults: defaults))
            #expect(!HydrangeaCutoverSwitch.keychainDualWrite.isEnabled(
                environment: env, defaults: defaults))
            #expect(!HydrangeaCutoverSwitch.scratchIndexName.isEnabled(
                environment: env, defaults: defaults))
        }
    }
}

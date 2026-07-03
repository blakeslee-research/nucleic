import Foundation
import Testing
import NucleicProtocol
import NucleicTailnet

@testable import NucleicCore

@Suite struct SyncTransportSettingTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "SyncTransportSettingTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func defaultsToLAN() {
        #expect(SyncTransportSetting.resolve(environment: [:], defaults: freshDefaults()) == .lan)
    }

    @Test func readsTheSettingsPickerValue() {
        let defaults = freshDefaults()
        defaults.set(SyncTransportHint.tailnet.rawValue, forKey: SyncTransportSetting.defaultsKey)
        #expect(SyncTransportSetting.resolve(environment: [:], defaults: defaults) == .tailnet)
    }

    @Test func envOverridesDefaults() {
        let defaults = freshDefaults()
        defaults.set(SyncTransportHint.lan.rawValue, forKey: SyncTransportSetting.defaultsKey)
        let env = [SyncTransportSetting.envKey: SyncTransportHint.tailnet.rawValue]
        #expect(SyncTransportSetting.resolve(environment: env, defaults: defaults) == .tailnet)
    }

    @Test func unknownValueFallsBackToLAN() {
        let env = [SyncTransportSetting.envKey: "quic"]
        #expect(SyncTransportSetting.resolve(environment: env, defaults: freshDefaults()) == .lan)
    }

    @Test func nodeNamesAreDNSLabelSafe() {
        #expect(TailnetConfig.nodeName(for: "Andrew's MacBook Pro") == "nucleic-andrew-s-macbook-pro")
        #expect(TailnetConfig.nodeName(for: "Mac", suffix: "-beta") == "nucleic-mac-beta")
        // Nothing usable in the name → stable fallback, never an empty label.
        #expect(TailnetConfig.nodeName(for: "😀🎉") == "nucleic-device")
    }
}

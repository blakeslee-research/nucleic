import Foundation
import Testing

@testable import HydrangeaMesh

/// Pins the SDK's path resolution to the app's `Sources/NucleicCore/NucleicPaths.swift` /
/// `LinuxSecretStore.swift` (the pre-cutover owner of Windows secrets). The SDK test target cannot
/// reach the app's module, so parity is enforced by these expected values plus the parity comments
/// at both definition sites.
@Suite("NucleicPaths parity")
struct NucleicPathsTests {
    private let appData = "/Users/u/AppData/Roaming"
    private let home = URL(fileURLWithPath: "/home/u", isDirectory: true)

    @Test("Windows data root carries the channel suffix for every channel")
    func windowsDataRootPerChannel() {
        let cases: [(suffix: String, dir: String)] = [
            ("", "Nucleic"), ("-rc", "Nucleic-rc"), ("-beta", "Nucleic-beta"),
            ("-canary", "Nucleic-canary"), ("-local", "Nucleic-local"),
        ]
        for (suffix, dir) in cases {
            let root = NucleicPaths.dataRoot(
                environment: ["APPDATA": appData], channelSuffix: suffix, windows: true)
            #expect(root.path == "\(appData)/\(dir)", "suffix \(suffix)")
            let secrets = NucleicPaths.secretsDirectory(
                environment: ["APPDATA": appData], channelSuffix: suffix, windows: true)
            #expect(secrets.path == "\(appData)/\(dir)/Secrets", "suffix \(suffix)")
        }
    }

    @Test("Windows secrets base resolves to %APPDATA%\\Nucleic<channel>\\Secrets")
    func windowsSecretsBase() {
        let url = NucleicPaths.secretsBaseDirectory(
            environment: ["APPDATA": appData], channelSuffix: "-beta", windows: true, home: home)
        #expect(url.path == "\(appData)/Nucleic-beta/Secrets")
    }

    @Test("NUCLEIC_DATA_DIR overrides the root and is not channel-suffixed")
    func dataDirOverride() {
        let env = ["APPDATA": appData, "NUCLEIC_DATA_DIR": "/data/custom"]
        for windows in [true, false] {
            let root = NucleicPaths.dataRoot(
                environment: env, channelSuffix: "-beta", windows: windows)
            #expect(root.path == "/data/custom")
        }
        let secrets = NucleicPaths.secretsBaseDirectory(
            environment: env, channelSuffix: "-beta", windows: true, home: home)
        #expect(secrets.path == "/data/custom/Secrets")
    }

    @Test("NUCLEIC_SECRETS_DIR beats NUCLEIC_DATA_DIR and the platform default")
    func secretsDirOverridePrecedence() {
        let env = [
            "APPDATA": appData, "NUCLEIC_DATA_DIR": "/data/custom",
            "NUCLEIC_SECRETS_DIR": "/secrets/here",
        ]
        for windows in [true, false] {
            let url = NucleicPaths.secretsBaseDirectory(
                environment: env, channelSuffix: "-local", windows: windows, home: home)
            #expect(url.path == "/secrets/here")
        }
    }

    @Test("empty overrides are ignored")
    func emptyOverridesIgnored() {
        let env = ["APPDATA": appData, "NUCLEIC_DATA_DIR": "", "NUCLEIC_SECRETS_DIR": ""]
        let url = NucleicPaths.secretsBaseDirectory(
            environment: env, channelSuffix: "-local", windows: true, home: home)
        #expect(url.path == "\(appData)/Nucleic-local/Secrets")
    }

    @Test("macOS and Linux resolution is unchanged and unsuffixed")
    func nonWindowsUnchanged() {
        let root = NucleicPaths.dataRoot(
            environment: ["APPDATA": appData], channelSuffix: "-beta", windows: false)
        #expect(root.lastPathComponent == "Nucleic")
        let secrets = NucleicPaths.secretsBaseDirectory(
            environment: [:], channelSuffix: "-beta", windows: false, home: home)
        #expect(secrets.path == "/home/u/.config/nucleic/secrets")
    }

    @Test("this build's channel suffix matches the define the SDK was compiled with")
    func compiledChannelSuffix() {
        #if NUCLEIC_STABLE
        #expect(NucleicPaths.channelSuffix == "")
        #elseif NUCLEIC_RC
        #expect(NucleicPaths.channelSuffix == "-rc")
        #elseif NUCLEIC_BETA
        #expect(NucleicPaths.channelSuffix == "-beta")
        #elseif NUCLEIC_CANARY
        #expect(NucleicPaths.channelSuffix == "-canary")
        #else
        #expect(NucleicPaths.channelSuffix == "-local")
        #endif
    }
}

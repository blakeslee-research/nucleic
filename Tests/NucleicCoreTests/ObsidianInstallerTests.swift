import Foundation
import Testing

@testable import NucleicCore

@Suite("Obsidian bridge installer", .serialized)
struct ObsidianInstallerTests {
    @Test func freshInstallCopiesBundledBridgeAndReportsVersion() async throws {
        let fixture = try Fixture(version: "1.2.0")
        let installer = ObsidianBridgeInstaller(resourceDirectory: fixture.resources)

        let result = try await installer.install(in: fixture.vault)

        #expect(result.installedVersion == "1.2.0")
        #expect(try installer.installedVersion(in: fixture.vault) == "1.2.0")
        #expect(try installer.needsUpdate(in: fixture.vault) == false)
        #expect(FileManager.default.fileExists(
            atPath: fixture.plugin.appendingPathComponent("main.js").path))
    }

    @Test func updatePreservesDataJSONAndComparesInstalledVersion() async throws {
        let fixture = try Fixture(version: "2.0.0")
        try fixture.writeInstalledPlugin(version: "1.0.0", data: #"{"token":"never-exported"}"#)
        let installer = ObsidianBridgeInstaller(resourceDirectory: fixture.resources)

        #expect(try installer.needsUpdate(in: fixture.vault))
        _ = try await installer.install(in: fixture.vault)

        #expect(try installer.installedVersion(in: fixture.vault) == "2.0.0")
        let data = String(decoding: try Data(
            contentsOf: fixture.plugin.appendingPathComponent("data.json")), as: UTF8.self)
        #expect(data == #"{"token":"never-exported"}"#)
    }

    @Test func refusesForeignPluginDirectoryWithoutChangingIt() async throws {
        let fixture = try Fixture(version: "1.0.0")
        try FileManager.default.createDirectory(at: fixture.plugin, withIntermediateDirectories: true)
        try Data(#"{"id":"other-plugin","version":"9.9.9"}"#.utf8)
            .write(to: fixture.plugin.appendingPathComponent("manifest.json"))

        do {
            _ = try await ObsidianBridgeInstaller(resourceDirectory: fixture.resources).install(in: fixture.vault)
            Issue.record("foreign plugin directory was overwritten")
        } catch let error as ObsidianBridgeInstaller.Error {
            guard case .foreignPlugin = error else { Issue.record("wrong error: \(error)"); return }
        }
        let manifest = String(decoding: try Data(
            contentsOf: fixture.plugin.appendingPathComponent("manifest.json")), as: UTF8.self)
        #expect(manifest.contains("other-plugin"))
    }

    @Test func failedStagingLeavesExistingPluginUntouched() async throws {
        let fixture = try Fixture(version: "1.0.0")
        try fixture.writeInstalledPlugin(version: "0.9.0", data: "state")
        try FileManager.default.removeItem(at: fixture.resources.appendingPathComponent("styles.css"))

        do {
            _ = try await ObsidianBridgeInstaller(resourceDirectory: fixture.resources).install(in: fixture.vault)
            Issue.record("install succeeded with incomplete bundle")
        } catch let error as ObsidianBridgeInstaller.Error {
            guard case .missingBundledFile = error else { Issue.record("wrong error: \(error)"); return }
        }
        #expect(try ObsidianBridgeInstaller(resourceDirectory: fixture.resources)
            .installedVersion(in: fixture.vault) == "0.9.0")
        #expect(String(decoding: try Data(contentsOf: fixture.plugin.appendingPathComponent("data.json")),
            as: UTF8.self) == "state")
    }

    private struct Fixture {
        let root: URL
        let vault: URL
        let resources: URL

        var plugin: URL {
            vault.appendingPathComponent(".obsidian/plugins/nucleic-bridge", isDirectory: true)
        }

        init(version: String) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            vault = root.appendingPathComponent("Vault", isDirectory: true)
            resources = root.appendingPathComponent("Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try Data("{\"id\":\"nucleic-bridge\",\"version\":\"\(version)\"}".utf8)
                .write(to: resources.appendingPathComponent("manifest.json"))
            try Data("module.exports = {};".utf8).write(to: resources.appendingPathComponent("main.js"))
            try Data(".nucleic {}".utf8).write(to: resources.appendingPathComponent("styles.css"))
        }

        func writeInstalledPlugin(version: String, data: String) throws {
            try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
            try Data("{\"id\":\"nucleic-bridge\",\"version\":\"\(version)\"}".utf8)
                .write(to: plugin.appendingPathComponent("manifest.json"))
            try Data(data.utf8).write(to: plugin.appendingPathComponent("data.json"))
        }
    }
}

import Foundation
import Testing
import HydrangeaNode

@testable import NucleicCore

@Suite("Hydrangea settings node store")
struct HydrangeaSettingsNodeStoreTests {
    @Test("the app facade loads and patches the node snapshot without a defaults authority")
    func loadAndApply() async throws {
        let backend = SettingsBackend()
        let store = HydrangeaSettingsNodeStore(
            loadSnapshot: { await backend.load() },
            applyPatch: { try await backend.apply($0) })

        #expect(try await store.load() == .defaults)
        let changed = try await store.apply(HydrangeaSettingsPatch(
            storageMode: .all,
            diskCapGiB: 32,
            snapshotSeconds: 45,
            relayAllowed: false,
            paranoidMode: true))
        #expect(changed.storageMode == .all)
        #expect(changed.diskCapGiB == 32)
        #expect(changed.snapshotSeconds == 45)
        #expect(!changed.relayAllowed)
        #expect(changed.paranoidMode)
        #expect(changed.revision == 1)
        #expect(try await store.load() == changed)
        #expect(await backend.patchCount == 1)
    }

    @Test("all five UI consumers read the projection and no frozen key remains in AppStorage")
    func productionSourceUsesNodeProjection() throws {
        let root = try repositoryRoot()
        let viewer = try source(
            root.appendingPathComponent(
                "Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift"))
        let settings = try source(root.appendingPathComponent("Sources/NucleicApp/SettingsView.swift"))
        let app = try source(root.appendingPathComponent("Sources/NucleicApp/NucleicApp.swift"))
        let appStore = try source(root.appendingPathComponent("Sources/NucleicCore/AppStore.swift"))
        let bridge = try source(
            root.appendingPathComponent("Sources/NucleicCore/AppStore+HydrangeaNode.swift"))

        for text in [viewer, settings, app] {
            #expect(!text.contains("@AppStorage(HydrangeaSettings."))
            #expect(!text.contains("HydrangeaSettings.storedStorageMode"))
        }
        #expect(viewer.contains("store.hydrangeaSettings.storageMode"))
        #expect(viewer.contains("store.hydrangeaSettings.diskCapGiB"))
        #expect(settings.contains("store.applyHydrangeaSettings"))
        #expect(settings.contains("store.hydrangeaSettings.relayAllowed"))
        #expect(settings.contains("store.hydrangeaSettings.paranoidMode"))
        #expect(app.contains("store.hydrangeaSettingsChangedHook"))
        #expect(appStore.contains("public internal(set) var hydrangeaSettings"))
        #expect(bridge.contains("case .settingsChanged(let settings)"))
        #expect(bridge.contains("try await node.applySettings"))
    }

    private func repositoryRoot() throws -> URL {
        var candidate = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while candidate.path != "/" {
            if FileManager.default.fileExists(
                atPath: candidate.appendingPathComponent("Package.swift").path)
            {
                return candidate
            }
            candidate.deleteLastPathComponent()
        }
        throw SettingsTestError.repositoryRootNotFound
    }

    private func source(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }
}

private actor SettingsBackend {
    private var snapshot = HydrangeaSettingsSnapshot.defaults
    private(set) var patchCount = 0

    func load() -> HydrangeaSettingsSnapshot { snapshot }

    func apply(_ patch: HydrangeaSettingsPatch) throws -> HydrangeaSettingsSnapshot {
        snapshot = try snapshot.applying(patch)
        patchCount += 1
        return snapshot
    }
}

private enum SettingsTestError: Error {
    case repositoryRootNotFound
}

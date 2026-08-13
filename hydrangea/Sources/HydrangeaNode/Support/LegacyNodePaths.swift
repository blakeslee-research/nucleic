// Extraction shim: checkpoint 2a has no public data-directory setting yet. This reproduces the
// current Nucleic Application Support root only as the standalone package's fallback paired-store
// location. The monorepo injects AppStore.transcriptsDir.deletingLastPathComponent() explicitly;
// delete this shim when Phase 7 gives HydrangeaNode its own data directory.
import Foundation

enum LegacyNodePaths {
    static var pairedDeviceStoreURL: URL {
        let root: URL
        if let override = ProcessInfo.processInfo.environment["NUCLEIC_DATA_DIR"],
           !override.isEmpty {
            root = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            root = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first?.appendingPathComponent("Nucleic", isDirectory: true)
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                    .appendingPathComponent("Nucleic", isDirectory: true)
        }
        return root.appendingPathComponent("paired-devices.json")
    }
}

// Extraction shim: supplies only Sources/NucleicCore/NucleicPaths.swift's dataRoot property,
// which TailnetTransport uses for tailnet state. The origin's unrelated run/log/project paths
// and Windows channel coupling stay outside this target.
import Foundation

enum NucleicPaths {
    static var dataRoot: URL {
        if let override = ProcessInfo.processInfo.environment["NUCLEIC_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?.appendingPathComponent("Nucleic", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("Nucleic", isDirectory: true)
    }

    #if os(Windows)
    static var secretsDirectory: URL {
        dataRoot.appendingPathComponent("Secrets", isDirectory: true)
    }
    #endif
}

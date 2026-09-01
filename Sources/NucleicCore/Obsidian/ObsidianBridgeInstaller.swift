import Foundation

/// Installs Nucleic's bundled bridge into a vault without ever exposing plugin files through the
/// general direct-file API. The resource directory is injected by NucleicApp because NucleicCore
/// cannot see the executable target's SwiftPM resource bundle.
///
/// `@unchecked` only because of the injected `FileManager`, which is not `Sendable`: the value is
/// never mutated after init and every call path here is a self-contained filesystem operation.
public struct ObsidianBridgeInstaller: @unchecked Sendable {
    public static let pluginID = "nucleic-bridge"
    public static let requiredFiles = ["manifest.json", "main.js", "styles.css"]

    public enum Error: LocalizedError, Sendable, Equatable {
        case invalidVault(String)
        case missingBundledFile(String)
        case invalidBundledManifest
        case foreignPlugin(expected: String, found: String?)
        case malformedInstalledManifest
        case unsafePluginPath
        case installFailed(String)

        public var errorDescription: String? {
            switch self {
            case .invalidVault(let path): "Obsidian vault directory does not exist: \(path)"
            case .missingBundledFile(let name): "Bundled Obsidian bridge file is missing: \(name)"
            case .invalidBundledManifest: "The bundled Obsidian bridge manifest is invalid."
            case .foreignPlugin(let expected, let found):
                "The existing plugin is \(found ?? "unidentified"), not \(expected); it was left untouched."
            case .malformedInstalledManifest: "The installed Nucleic bridge manifest is invalid."
            case .unsafePluginPath: "The bridge plugin path escapes the selected vault."
            case .installFailed(let message): "Could not install the Obsidian bridge: \(message)"
            }
        }
    }

    public enum Enablement: Sendable, Equatable {
        case enabled
        case manualRequired(String)
    }

    public struct InstallResult: Sendable, Equatable {
        public let installedVersion: String
        public let previousVersion: String?
        public let enablement: Enablement
    }

    private struct Manifest: Decodable {
        let id: String
        let version: String
    }

    public let resourceDirectory: URL
    private let fileManager: FileManager

    public init(resourceDirectory: URL, fileManager: FileManager = .default) {
        self.resourceDirectory = resourceDirectory
        self.fileManager = fileManager
    }

    /// Install or update from the injected bundle resource. Plugin enablement is deliberately
    /// best-effort: copying the trusted artifact is useful even when Obsidian is not running.
    public func install(
        in vaultURL: URL, manager: ObsidianManager? = nil, vaultID: String? = nil
    ) async throws -> InstallResult {
        let sourceManifest = try bundledManifest()
        guard sourceManifest.id == Self.pluginID else { throw Error.invalidBundledManifest }
        let vault = try validatedVault(vaultURL)
        let pluginDirectory = try pluginDirectory(in: vault)
        let oldVersion = try installedVersion(at: pluginDirectory)
        try validateExistingPlugin(at: pluginDirectory)
        try installAtomically(sourceManifest: sourceManifest, at: pluginDirectory)

        let enablement: Enablement
        if let manager, let vaultID {
            switch await manager.plugins(ObsidianPluginsRequest(
                vaultID: vaultID, action: .enable, id: Self.pluginID
            )) {
            case .ran:
                enablement = .enabled
            case .denied(let message), .failed(let message):
                enablement = .manualRequired(message)
            }
        } else {
            enablement = .manualRequired(
                "Open Obsidian and enable the Nucleic Bridge community plugin manually.")
        }
        return InstallResult(
            installedVersion: sourceManifest.version, previousVersion: oldVersion, enablement: enablement)
    }

    public func installedVersion(in vaultURL: URL) throws -> String? {
        try installedVersion(at: try pluginDirectory(in: validatedVault(vaultURL)))
    }

    public func needsUpdate(in vaultURL: URL) throws -> Bool {
        guard let installed = try installedVersion(in: vaultURL) else { return true }
        return Self.compareVersions(installed, try bundledManifest().version) == .orderedAscending
    }

    private func bundledManifest() throws -> Manifest {
        for name in Self.requiredFiles where !fileManager.fileExists(
            atPath: resourceDirectory.appendingPathComponent(name).path
        ) { throw Error.missingBundledFile(name) }
        do {
            return try JSONDecoder().decode(
                Manifest.self, from: Data(contentsOf: resourceDirectory.appendingPathComponent("manifest.json")))
        } catch { throw Error.invalidBundledManifest }
    }

    private func validatedVault(_ url: URL) throws -> URL {
        let vault = url.standardizedFileURL.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard fileManager.fileExists(atPath: vault.path, isDirectory: &directory), directory.boolValue
        else { throw Error.invalidVault(vault.path) }
        return vault
    }

    private func pluginDirectory(in vault: URL) throws -> URL {
        let obsidian = vault.appendingPathComponent(".obsidian", isDirectory: true)
        let plugins = obsidian.appendingPathComponent("plugins", isDirectory: true)
        let plugin = plugins.appendingPathComponent(Self.pluginID, isDirectory: true)
        // Match ObsidianVaultFiles' filesystem-boundary discipline: reject a symlinked parent or
        // plugin directory that resolves outside the selected vault before writing anything.
        let existing = nearestExistingAncestor(of: plugin)
        guard contains(existing.resolvingSymlinksInPath(), in: vault) else { throw Error.unsafePluginPath }
        return plugin
    }

    private func validateExistingPlugin(at plugin: URL) throws {
        guard fileManager.fileExists(atPath: plugin.path) else { return }
        var directory: ObjCBool = false
        guard fileManager.fileExists(atPath: plugin.path, isDirectory: &directory), directory.boolValue
        else { throw Error.foreignPlugin(expected: Self.pluginID, found: nil) }
        let manifest = plugin.appendingPathComponent("manifest.json")
        guard fileManager.fileExists(atPath: manifest.path) else {
            throw Error.foreignPlugin(expected: Self.pluginID, found: nil)
        }
        let parsed: Manifest
        do { parsed = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest)) }
        catch { throw Error.malformedInstalledManifest }
        guard parsed.id == Self.pluginID else {
            throw Error.foreignPlugin(expected: Self.pluginID, found: parsed.id)
        }
    }

    private func installedVersion(at plugin: URL) throws -> String? {
        guard fileManager.fileExists(atPath: plugin.path) else { return nil }
        try validateExistingPlugin(at: plugin)
        do {
            return try JSONDecoder().decode(
                Manifest.self, from: Data(contentsOf: plugin.appendingPathComponent("manifest.json"))).version
        } catch { throw Error.malformedInstalledManifest }
    }

    private func installAtomically(sourceManifest: Manifest, at plugin: URL) throws {
        let plugins = plugin.deletingLastPathComponent()
        let obsidian = plugins.deletingLastPathComponent()
        try fileManager.createDirectory(at: plugins, withIntermediateDirectories: true)
        let stage = obsidian.appendingPathComponent(".nucleic-bridge-stage-\(UUID().uuidString)", isDirectory: true)
        let backup = obsidian.appendingPathComponent(".nucleic-bridge-backup-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: stage) }

        do {
            try fileManager.createDirectory(at: stage, withIntermediateDirectories: false)
            // Preserve bridge state and any future bridge-owned files while replacing only the
            // signed-in-bundle surface. This specifically keeps data.json across upgrades.
            if fileManager.fileExists(atPath: plugin.path) {
                for item in try fileManager.contentsOfDirectory(at: plugin, includingPropertiesForKeys: nil) {
                    try fileManager.copyItem(at: item, to: stage.appendingPathComponent(item.lastPathComponent))
                }
            }
            for name in Self.requiredFiles {
                let source = resourceDirectory.appendingPathComponent(name)
                let destination = stage.appendingPathComponent(name)
                try? fileManager.removeItem(at: destination)
                try fileManager.copyItem(at: source, to: destination)
            }
            // Confirm the staged files before moving the known-good directory aside.
            let staged = try JSONDecoder().decode(
                Manifest.self, from: Data(contentsOf: stage.appendingPathComponent("manifest.json")))
            guard staged.id == Self.pluginID, staged.version == sourceManifest.version
            else { throw Error.invalidBundledManifest }

            let hadExisting = fileManager.fileExists(atPath: plugin.path)
            if hadExisting { try fileManager.moveItem(at: plugin, to: backup) }
            do {
                try fileManager.moveItem(at: stage, to: plugin)
                if hadExisting { try? fileManager.removeItem(at: backup) }
            } catch {
                if hadExisting, !fileManager.fileExists(atPath: plugin.path),
                   fileManager.fileExists(atPath: backup.path) {
                    try? fileManager.moveItem(at: backup, to: plugin)
                }
                throw error
            }
        } catch let error as Error { throw error }
        catch { throw Error.installFailed(error.localizedDescription) }
    }

    private func nearestExistingAncestor(of url: URL) -> URL {
        var candidate = url
        while !fileManager.fileExists(atPath: candidate.path), candidate.path != "/" {
            candidate.deleteLastPathComponent()
        }
        return candidate
    }

    private func contains(_ candidate: URL, in root: URL) -> Bool {
        let prefix = root.path == "/" ? "/" : root.path + "/"
        return candidate.path == root.path || candidate.path.hasPrefix(prefix)
    }

    private static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let right = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

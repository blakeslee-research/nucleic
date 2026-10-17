import Foundation
import HydrangeaCore

/// What autoship keeps out of the branches it lands: files an agent left in its checkout that are
/// not source — build output, OS and editor litter, logs, local secrets, oversized binaries.
///
/// `GeneratedOutputGuard` already leaves wholly-untracked generated *directories* out of every
/// commit Nucleic makes. That guard is shared with the Hydrangea snapshotter, so it may only skip
/// what is regenerable — a transfer that dropped an untracked `.env` would lose it. Autoship can be
/// stricter, because what it leaves out stays on disk in the chat's checkout, uncommitted: this
/// list is applied only when autoship (or a worker handing back) commits and lands the branch, and
/// only to files the branch would *add* to its target. A file the target already tracks ships like
/// any other edit, and a manual Integrate is untouched — the way to land one of these on purpose.
enum ShipExclusion {
    /// A new file larger than this is kept out unless Git LFS stores it. GitHub warns at 50 MB and
    /// refuses 100 MB, and nothing an agent legitimately writes as source comes near either.
    static let maxFileBytes: UInt64 = 50 * 1024 * 1024

    /// OS litter and credential files that never belong in a shared history.
    static let names: Set<String> = [
        ".DS_Store", "Thumbs.db", "ehthumbs.db", "desktop.ini", ".netrc",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
    ]
    /// Compiled objects, editor swap files, logs, and private-key containers.
    static let extensions: Set<String> = [
        "pyc", "pyo", "o", "class", "swp", "swo", "log", "pem", "p12", "pfx",
    ]
    /// `.env.<suffix>` files that are meant to be committed: the checked-in template, not the values.
    private static let envTemplateSuffixes: Set<String> = [
        "example", "sample", "template", "dist", "defaults",
    ]

    /// Whether `path`'s name alone marks it unshippable — no filesystem access.
    static func excludedByName(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last else { return false }
        if components.dropLast().contains(where: GeneratedOutputGuard.directoryNames.contains) {
            return true
        }
        if names.contains(name) || name.hasSuffix("~") { return true }
        if name == ".env" { return true }
        if name.hasPrefix(".env.") {
            return !envTemplateSuffixes.contains(String(name.dropFirst(".env.".count)).lowercased())
        }
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && extensions.contains(ext)
    }

    /// The subset of `paths` (relative to `root`) autoship keeps out: by name, by sitting under a
    /// generated-output directory (`GeneratedOutputGuard`'s rules, which can need the filesystem —
    /// a `CACHEDIR.TAG` marker, a .NET project beside `bin`/`obj`), or by size. Paths that no
    /// longer exist on disk are judged by name only.
    static func unshippable(_ paths: [String], in root: String, git: GitRunner) async -> [String] {
        let rootURL = URL(fileURLWithPath: root)
        var generatedDirectory: [String: Bool] = [:]
        func underGeneratedDirectory(_ path: String) -> Bool {
            var components = path.split(separator: "/").map(String.init)
            components.removeLast()
            var prefix = ""
            for component in components {
                prefix = prefix.isEmpty ? component : prefix + "/" + component
                let hit = generatedDirectory[prefix] ?? GeneratedOutputGuard.isGeneratedDirectory(
                    rootURL.appendingPathComponent(prefix))
                generatedDirectory[prefix] = hit
                if hit { return true }
            }
            return false
        }

        var excluded: [String] = []
        for path in paths {
            if excludedByName(path) || underGeneratedDirectory(path) {
                excluded.append(path)
                continue
            }
            let attributes = try? FileManager.default.attributesOfItem(
                atPath: rootURL.appendingPathComponent(path).path)
            guard let size = (attributes?[.size] as? NSNumber)?.uint64Value, size > maxFileBytes
            else { continue }
            // An LFS-tracked file commits as a small pointer; the size is the point of LFS.
            let filter = try? await git.run(["check-attr", "filter", "--", path], in: root)
            if filter?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(": lfs") == true {
                continue
            }
            excluded.append(path)
        }
        return excluded
    }
}

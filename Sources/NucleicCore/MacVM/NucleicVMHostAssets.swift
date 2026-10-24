// Where the app ships the files the VM engine stages into guests (the engine configuration's
// `assetLocator`, C1 D4+M3, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3.3): the app bundle's
// `Resources/macvm/` and `Resources/LinuxAssets/` (`scripts/package-app.sh`), else, for a dev/SwiftPM
// run, the source tree this file sits in. Every lookup is the one the engine made itself before the
// move, byte for byte.
//
// Compiled only where MacVMEngine.swift is (Package.swift excludes it on Linux and Windows).
#if os(macOS)
import Foundation
import HydrangeaWorkspacesDarwin

extension MacVMEngine {
    /// The app's ``Configuration/assetLocator``, over the running app's bundle and source tree.
    public static let nucleicAssetLocator: @Sendable (HostAsset) -> [URL] = { asset in
        nucleicHostAssets(
            asset, bundleResourceURL: Bundle.main.resourceURL, devRepoRoot: devRepoRoot(),
            environment: ProcessInfo.processInfo.environment)
    }

    /// Where `asset` is for a bundle with `bundleResourceURL` and a source tree at `devRepoRoot`.
    static func nucleicHostAssets(
        _ asset: HostAsset, bundleResourceURL: URL?, devRepoRoot: URL?,
        environment: [String: String]
    ) -> [URL] {
        let fm = FileManager.default
        func bundled(_ name: String, executable: Bool = false) -> URL? {
            guard let url = bundleResourceURL?.appendingPathComponent("macvm/\(name)") else {
                return nil
            }
            let present = executable
                ? fm.isExecutableFile(atPath: url.path) : fm.fileExists(atPath: url.path)
            return present ? url : nil
        }
        func script(_ name: String) -> [URL] {
            if let url = bundled(name) { return [url] }
            return devRepoRoot.map { [$0.appendingPathComponent("scripts/\(name)")] } ?? []
        }
        switch asset {
        case .macOSProvisionScript:
            return script("provision-macos-guest.sh")
        case .policyGrantsScript:
            return script("macvm-policy-grants.sh")
        case .quietNotificationsScript:
            return script("macvm-quiet-notifications.sh")
        case .macOSAgentApp:
            let appName = VMGuestBranding.nucleic.agent.appBundleName
            if let url = bundled(appName) { return [url] }
            guard let root = devRepoRoot else { return [] }
            let dist = root.appendingPathComponent("guest/NucleicVMAgent/dist/\(appName)")
            if fm.fileExists(atPath: dist.path) { return [dist] }
            // Dev convenience: build it once via the same script the packaging step uses.
            let build = Process()
            build.executableURL = URL(fileURLWithPath: "/bin/bash")
            build.arguments = [root.appendingPathComponent("scripts/build-vm-agent.sh").path]
            build.standardOutput = Pipe()
            build.standardError = Pipe()
            try? build.run()
            build.waitUntilExit()
            return fm.fileExists(atPath: dist.path) ? [dist] : []
        case .hydrashell:
            // Bundled (`scripts/package-app.sh`, which fails rather than shipping without it), or
            // the `scripts/build-hydrashell-macos.sh` output. Deliberately no build-on-demand: a
            // silent multi-minute cargo build inside provisioning is worse than failing fast.
            if let url = bundled("hydrashell", executable: true) { return [url] }
            guard let root = devRepoRoot else { return [] }
            let dist = root.appendingPathComponent("hydrangea/shell/dist/macos/hydrashell")
            return fm.isExecutableFile(atPath: dist.path) ? [dist] : []
        case .mdmPolicyProfileDirectories:
            return nucleicMDMPolicyProfileDirectories(
                bundleResourceURL: bundleResourceURL, devRepoRoot: devRepoRoot)
        case .linuxAsset(let relativePath):
            if let override = environment["NUCLEIC_LINUX_ASSETS"] {
                let url = URL(fileURLWithPath: override).appendingPathComponent(relativePath)
                if fm.fileExists(atPath: url.path) { return [url] }
            }
            if let res = bundleResourceURL {
                let url = res.appendingPathComponent("LinuxAssets")
                    .appendingPathComponent(relativePath)
                if fm.fileExists(atPath: url.path) { return [url] }
            }
            // Dev fallback: …/Sources/NucleicCore/MacVM/<thisfile> → repo root is four levels up.
            let repoRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            return [repoRoot.appendingPathComponent(relativePath)]
        }
    }

    /// The built-in MDM policy profiles' candidate directories: a packaged app's `Resources/macvm`,
    /// then the source tree's `scripts/macos-notification-fix`.
    static func nucleicMDMPolicyProfileDirectories(
        bundleResourceURL: URL?, devRepoRoot: URL?
    ) -> [URL] {
        [
            bundleResourceURL?.appendingPathComponent("macvm", isDirectory: true),
            devRepoRoot?.appendingPathComponent("scripts/macos-notification-fix", isDirectory: true),
        ].compactMap { $0 }
    }

    /// Locate the repo root from this source file (dev/SwiftPM runs only): ascend until
    /// `scripts/provision-macos-guest.sh` is found. `nil` from a shipped app (no source tree).
    static func devRepoRoot() -> URL? {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            if FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("scripts/provision-macos-guest.sh").path)
            {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }
}
#endif

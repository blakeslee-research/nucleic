import Foundation
#if arch(arm64)
import Virtualization
#endif

extension MacVMEngine {
    // MARK: - Linux base bundle resolution

    /// Resolve the golden **Linux** base bundle to clone from, without kicking off the (heavy) build.
    /// Order: a user-supplied prebuilt bundle if configured and complete, else the engine's own built
    /// Linux base. When neither exists, throw `.baseImageMissing` pointing at the explicit build path —
    /// the multi-GB kernel/rootfs download + desktop provisioning is a deliberate one-time action, never
    /// a surprise on an agent's first turn (mirrors ``ensureBaseBundle`` for macOS).
    func ensureLinuxBaseBundle() throws -> MacVMBundle {
        if let prebuilt = MacVMSettings.linuxBasePrebuiltPath {
            let bundle = MacVMBundle(root: URL(fileURLWithPath: prebuilt))
            if bundle.isComplete(for: .linux) { return bundle }
            throw MacVMError.baseImageMissing(
                "the configured prebuilt Linux base at \(prebuilt) is missing its kernel/initrd/rootfs")
        }
        let built = MacVMBundle(root: builtLinuxBaseDir)
        if built.isComplete(for: .linux) { return built }
        throw MacVMError.baseImageMissing(
            "no Linux base image has been built yet. Build it once via Settings ▸ Virtual Machines ▸ "
                + "Build Linux base image.")
    }

    /// The current Linux base bundle's provisioning status (from its `bundle.json`), for the settings
    /// panel. Prefers a configured prebuilt bundle, else the engine-built one; all-false when neither
    /// is complete. `os` is forced to `.linux` so the panel renders the Linux summary.
    public func currentLinuxBaseStatus() -> MacVMBaseStatus {
        let bundle = MacVMSettings.linuxBasePrebuiltPath.map { MacVMBundle(root: URL(fileURLWithPath: $0)) }
            ?? MacVMBundle(root: builtLinuxBaseDir)
        guard bundle.isComplete(for: .linux) else {
            return MacVMBaseStatus(os: .linux)
        }
        var status = readBaseStatus(bundle)
        status.installed = true
        status.os = .linux
        return status
    }

    /// Filesystem path of the current (complete) Linux base bundle, or `nil` when none exists.
    public func linuxBaseBundleRootPath() -> String? {
        let bundle = MacVMSettings.linuxBasePrebuiltPath.map { MacVMBundle(root: URL(fileURLWithPath: $0)) }
            ?? MacVMBundle(root: builtLinuxBaseDir)
        return bundle.isComplete(for: .linux) ? bundle.root.path : nil
    }
}

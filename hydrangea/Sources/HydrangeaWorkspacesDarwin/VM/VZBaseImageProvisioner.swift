// The VM engine's `VMBaseImageProvisioner` (C1 D4, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3):
// the SDK's base port over the engine's own base resolution, which reads the base-image host
// (``VZWorkspaceEngine/baseImageHost``) and the host's prebuilt-base settings. Resolution only: building,
// reprovisioning and deleting a base are the engine's own entry points. Generic over the engine's
// `ensureBaseBundle`, so it names no host (the app calls it `NucleicVMBaseImageProvisioner`).
// macOS only, like every HydrangeaWorkspacesDarwin source.
#if os(macOS)
import Foundation
import HydrangeaWorkspaces

/// Resolves the base a clone boots from exactly as ``VZWorkspaceEngine/ensureRunning(_:)`` does: a
/// configured prebuilt bundle when complete, else the engine-built base when it passes the current
/// recipe and policy gate, else the engine's actionable error. Never starts a build.
public struct VZBaseImageProvisioner: VMBaseImageProvisioner {
    public let engine: VZWorkspaceEngine

    public init(engine: VZWorkspaceEngine) {
        self.engine = engine
    }

    public func readyBase(for base: VMBaseImageRef) async throws -> VMBundleRef {
        guard base.variant.isEmpty else {
            throw MacVMWorkspaceEngineError.baseVariantUnsupported(base)
        }
        return try await engine.readyBaseBundle(for: WorkspaceGuestOS(base.guestOS))
    }

    public func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus {
        await engine.workspaceBaseStatus(WorkspaceGuestOS(guestOS))
    }
}

extension VZWorkspaceEngine {
    /// The base port over this engine (C1 D4): the host's, from
    /// ``VZWorkspaceEngine/Configuration/baseImageProvisioner`` (D6; the app's configuration passes this
    /// file's), else this file's resolution, which is the engine's own.
    public nonisolated var baseImageProvisioner: any VMBaseImageProvisioner {
        configuration.baseImageProvisioner?(self) ?? VZBaseImageProvisioner(engine: self)
    }

    /// This engine's answers to the base-image port (C1 M2), from
    /// ``VZWorkspaceEngine/Configuration/baseImageHost``: the host's package selection, bundled apps, git
    /// credentials and identity store, with the account, keys and `presentVM` the host builds over
    /// this engine (its resolved agent password, its surfaces).
    public nonisolated var baseImageHost: any MacOSBaseImageHostPort {
        configuration.baseImageHost(self)
    }

    /// Show or hide `name` for a person: a computer-use session VM through its operator-assist viewer,
    /// a base-maintenance guest (provisioning, the MDM approval) through its observer window. What a
    /// base-image host's `presentVM` does.
    public func presentBaseImageVM(_ name: String, visible: Bool) async {
        if hasComputerSurface(name) {
            await presentOperatorAssist(name: name, visible: visible)
        } else {
            await surfaceHost?.setObserverVisible(name: name, visible: visible)
        }
    }

    /// ``ensureBaseBundle(for:)`` as the SDK's bundle reference. A bundle outside the engine's own
    /// store is the user's prebuilt base.
    func readyBaseBundle(for os: WorkspaceGuestOS) async throws -> VMBundleRef {
        let bundle = try await ensureBaseBundle(for: os)
        let built = configuration.layout.builtBase(for: os.workspaceGuestOS)
        return VMBundleRef(
            root: bundle.root, guestOS: os.workspaceGuestOS,
            isPrebuilt: bundle.root.standardizedFileURL.path != built.standardizedFileURL.path)
    }

    /// Ready when a clone could boot from the base right now; building while a build or reprovision
    /// holds it; stale when a bundle is installed but fails the gate; else missing.
    func workspaceBaseStatus(_ os: WorkspaceGuestOS) async -> VMBaseStatus {
        if let reason = Self.unsupportedReason { return .unavailable(reason) }
        do {
            _ = try await ensureBaseBundle(for: os)
            return .ready
        } catch {
            var busy = baseBuilding && baseBuildGuest == os
            if let vmError = error as? MacVMError, case .baseBusy = vmError { busy = true }
            if busy { return .building(progress: baseProgress?.fraction) }
            let installed = os == .linux
                ? currentLinuxBaseStatus().installed : currentBaseStatus().installed
            return installed ? .stale("\(error)") : .missing
        }
    }
}
#endif

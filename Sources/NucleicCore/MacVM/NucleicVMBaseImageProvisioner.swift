// The app's `VMBaseImageProvisioner` (C1 D4, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3):
// the SDK's base port over the engine's own base resolution, which reads the M1/M2 base-image host
// (`MacVMEngine.baseImageHost`) and the user's prebuilt-base settings. Resolution only: building,
// reprovisioning and deleting a base stay on `MacVMManager` until M3 moves the pipeline behind this
// port. Compiled only where MacVMEngine.swift is (Package.swift excludes it on Linux and Windows).
#if os(macOS)
import Foundation

/// Resolves the base a clone boots from exactly as ``MacVMEngine/ensureRunning(_:)`` does: a
/// configured prebuilt bundle when complete, else the engine-built base when it passes the current
/// recipe and policy gate, else the engine's actionable error. Never starts a build.
public struct NucleicVMBaseImageProvisioner: VMBaseImageProvisioner {
    public let engine: MacVMEngine

    public init(engine: MacVMEngine) {
        self.engine = engine
    }

    public func readyBase(for base: VMBaseImageRef) async throws -> VMBundleRef {
        guard base.variant.isEmpty else {
            throw MacVMWorkspaceEngineError.baseVariantUnsupported(base)
        }
        return try await engine.readyBaseBundle(for: GuestOS(base.guestOS))
    }

    public func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus {
        await engine.workspaceBaseStatus(GuestOS(guestOS))
    }
}

extension MacVMEngine {
    /// The base port over this engine (C1 D4): the host's, from
    /// ``MacVMEngine/Configuration/baseImageProvisioner`` (D6; the app's `.nucleic` configuration
    /// passes this file's), else this file's resolution, which is the engine's own.
    public nonisolated var baseImageProvisioner: any VMBaseImageProvisioner {
        configuration.baseImageProvisioner?(self) ?? NucleicVMBaseImageProvisioner(engine: self)
    }

    /// ``ensureBaseBundle(for:)`` as the SDK's bundle reference. A bundle outside the engine's own
    /// store is the user's prebuilt base.
    func readyBaseBundle(for os: GuestOS) async throws -> VMBundleRef {
        let bundle = try await ensureBaseBundle(for: os)
        let built = configuration.layout.builtBase(for: os.workspaceGuestOS)
        return VMBundleRef(
            root: bundle.root, guestOS: os.workspaceGuestOS,
            isPrebuilt: bundle.root.standardizedFileURL.path != built.standardizedFileURL.path)
    }

    /// Ready when a clone could boot from the base right now; building while a build or reprovision
    /// holds it; stale when a bundle is installed but fails the gate; else missing.
    func workspaceBaseStatus(_ os: GuestOS) async -> VMBaseStatus {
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

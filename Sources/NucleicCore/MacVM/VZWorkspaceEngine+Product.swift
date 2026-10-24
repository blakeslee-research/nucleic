// The app's names for the Virtualization VM engine and its macOS base-image pipeline, which moved into
// the SDK's macOS-only HydrangeaWorkspacesDarwin target in the D4+M3 move
// (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3.3), mirroring Container/ContainerEngine+Product.swift.
// Every engine input is `MacVMEngine.Configuration.nucleic(...)` (MacVMManager+Product.swift), so no
// call site changed. Linux and Windows have the LinuxSupport.swift stubs instead.
#if os(macOS)
import Foundation
import HydrangeaWorkspacesDarwin

/// The app's name for the SDK's VM engine, so no call site changed.
public typealias MacVMEngine = VZWorkspaceEngine
/// One VM bundle's on-disk layout (the golden base or a session clone).
public typealias MacVMBundle = HydrangeaWorkspacesDarwin.MacVMBundle
/// Why a `VMWorkspaceEngine` call on the engine failed.
public typealias MacVMWorkspaceEngineError = HydrangeaWorkspacesDarwin.MacVMWorkspaceEngineError
/// The base port over the engine, under its pre-move name (the SDK names it for the engine it
/// resolves through).
public typealias NucleicVMBaseImageProvisioner = VZBaseImageProvisioner

extension VZWorkspaceEngine {
    /// The MDM bring-up's error taxonomy under its pre-move name (renamed because the SDK may not
    /// spell the product's orchestration vocabulary).
    public typealias MDMOrchestrationError = MDMBringUpError
}
#endif

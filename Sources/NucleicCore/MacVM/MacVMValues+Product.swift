// The app's names for the VM engine's portable value types, which moved into the SDK's
// HydrangeaWorkspaces/VM/Engine in the D4+M3 move (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §2.3.3), plus the one product value the move pulled out of them: the spec's defaults, which are the
// app's settings. The moved types keep their names and reach every file through HydrangeaRuntime's
// re-export of HydrangeaWorkspaces, so only the renamed ones need an alias here.
//
// Compiled on every platform (it names no engine type), like the moved files themselves.
import Foundation
import HydrangeaWorkspaces

/// Which guest operating system a VM boots: the SDK's `WorkspaceGuestOS` since C1 D6 (same cases and
/// raw values, so every stored or encoded value reads back unchanged).
public typealias GuestOS = WorkspaceGuestOS

/// A point-in-time reading for a running guest, for the VM panel's resource monitor: the SDK's
/// `WorkspaceUsageSample` since C1 D6 (the VM engine reports no I/O counter).
public typealias MacVMResourceSample = WorkspaceUsageSample

/// A guest-space point (1920×1200 framebuffer coordinates); the SDK's `VMSurfacePoint`.
public typealias Point = VMSurfacePoint

extension MacVMSpec {
    /// A spec with the app's VM settings for whatever the caller leaves out: CPUs, memory, idle
    /// timeout and the agent account. The four are optional rather than defaulted so this never has
    /// the SDK initializer's exact signature: a call naming all four resolves to the SDK's, and this
    /// one forwards to it.
    public init(
        name: String,
        os: GuestOS = .macOS,
        cpus: Int? = nil,
        memoryGiB: Int? = nil,
        mounts: [Mount] = [],
        workdir: String? = nil,
        env: [String: String] = [:],
        idleTimeout: TimeInterval? = nil,
        sshUser: String? = nil,
        computerUse: Bool = false
    ) {
        self.init(
            name: name, os: os,
            cpus: cpus ?? MacVMSettings.defaultVMCPUs,
            memoryGiB: memoryGiB ?? MacVMSettings.defaultVMMemoryGiB,
            mounts: mounts, workdir: workdir, env: env,
            idleTimeout: idleTimeout ?? TimeInterval(MacVMSettings.defaultIdleTimeoutSeconds),
            sshUser: sshUser ?? MacVMSettings.defaultSSHUser,
            computerUse: computerUse)
    }
}

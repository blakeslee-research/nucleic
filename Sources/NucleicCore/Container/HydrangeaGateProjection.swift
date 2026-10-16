import Foundation

// Kernel gate G3 (docs/HYDRANGEAOS_KERNEL_GATE.md): the app's side of the gate projection. The
// projection, the plan and rule values, the subjects and the event decoding moved into the SDK in
// C1 W3 (hydrangea/Sources/HydrangeaWorkspaces/Gate/), unchanged byte for byte (pinned by the SDK's
// GateGoldenTests); the types keep their names there, so app code reads them as before. What stays
// here is the app's setting and its name for the mode.

// MARK: - Mode switch

/// The guest kernel gate's mode, mirroring the vendored `GateMode` and the kernel's
/// `/sys/kernel/security/hydrangeaos_gate/mode`. The app's name for the SDK's `WorkspaceGateMode`
/// (C1 plan §1.1 name rule): same raw values, so the stored setting strings read back unchanged.
public typealias HydrangeaGateMode = WorkspaceGateMode

extension ContainerServiceSettings {
    /// Developer/experimental switch for the guest kernel gate (`off` / `observe` / `enforce`).
    /// Defaults to **observe** until the enforcement dogfood week (docs/HYDRANGEAOS_KERNEL_GATE.md
    /// G3 status): `defaults write <bundle-id> nucleic.container.kernelGateMode enforce` turns
    /// EPERM on, `off` is the kill switch. Mapped into `WorkspacePolicy.gate.mode`
    /// (``workspacePolicy()``), which the coordinator reads at every policy push, so a change
    /// reaches running containers on their next lock change or session exec.
    public static let kernelGateModeKey = "nucleic.container.kernelGateMode"

    public static var kernelGateMode: HydrangeaGateMode {
        defaults.string(forKey: kernelGateModeKey).flatMap(HydrangeaGateMode.init(rawValue:))
            ?? .observe
    }
}

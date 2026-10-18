#if os(macOS)
import Containerization
import HydrangeaWorkspaces

/// The kernel gate transport ``ContainerizationWorkspaceEngine/gateTransport(name:)`` hands out: the
/// SDK's shared ``HydrangeaGateGuestTransport`` over this engine's dialer. The Linux microVM engine
/// uses the same transport with its own dialer (`MicroVMGateTransport`).
typealias LinuxContainerGateTransport = HydrangeaGateGuestTransport<LinuxContainerGateDialer>

extension HydrangeaGateGuestTransport where Dialer == LinuxContainerGateDialer {
    /// The gate of `container`'s current VM generation, identified by `generationID`.
    init(container: LinuxContainer, generationID: String) {
        self.init(dialer: LinuxContainerGateDialer(container: container), generationID: generationID)
    }
}

/// One container VM's guest gate through the vendored gate client (vendored patch #21:
/// `LinuxContainer.setGatePolicy(_:)` / `gateEvents(onBatch:)`, which dial the guest agent over the
/// Virtualization vsock). The conversion to and from the vendored types lives only here, so the
/// projection, coordinator and transport stay platform-neutral.
struct LinuxContainerGateDialer: HydrangeaGateGuestDialer {
    let container: LinuxContainer

    func applyGatePolicy(_ policy: HydrangeaGateWirePolicy) async throws -> HydrangeaGateApplyResult {
        let result = try await container.setGatePolicy(Self.policy(policy))
        return HydrangeaGateApplyResult(
            supported: result.supported, registeredSubjects: result.registeredSubjects,
            mode: result.mode)
    }

    func streamGateEvents(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void)
        async throws
    {
        try await container.gateEvents { batch in
            await onBatch(batch.map(Self.raw))
        }
    }

    static func policy(_ policy: HydrangeaGateWirePolicy) -> GatePolicy {
        let mode: GateMode
        switch policy.mode {
        case .off: mode = .off
        case .observe: mode = .observe
        case .enforce: mode = .enforce
        }
        return GatePolicy(
            mode: mode,
            roots: policy.roots,
            rules: policy.rules.map {
                GateRule(
                    subjectID: $0.subjectID, read: $0.read, write: $0.write, enforce: $0.enforce,
                    path: $0.path)
            },
            bindings: policy.bindings.map {
                GateBinding(containerID: $0.containerID, execID: $0.execID, subjectID: $0.subjectID)
            })
    }

    static func raw(_ e: GateEvent) -> HydrangeaGateRawEvent {
        let kind: HydrangeaGateRawEvent.Kind
        switch e.kind {
        case .exec: kind = .exec
        case .write: kind = .write
        case .read: kind = .read
        case .connect: kind = .connect
        case .mount: kind = .mount
        case .unknown(let v): kind = .unknown(v)
        }
        let action: HydrangeaGateRawEvent.Action
        switch e.action {
        case .observed: action = .observed
        case .wouldDeny: action = .wouldDeny
        case .denied: action = .denied
        case .reported: action = .reported
        case .unknown(let v): action = .unknown(v)
        }
        return HydrangeaGateRawEvent(
            seq: e.seq, subjectID: e.subjectID, cgroupID: e.cgroupID, dropped: e.dropped,
            pid: e.pid, kind: kind, action: action, aux: e.aux, comm: e.comm, path: e.path)
    }
}
#endif

#if os(macOS)
import Containerization
import HydrangeaWorkspaces

/// `HydrangeaGateTransport` over one container VM generation's vendored gate client (vendored
/// patch #21: `LinuxContainer.setGatePolicy(_:)` / `gateEvents(onBatch:)`), what
/// ``ContainerizationWorkspaceEngine/gateTransport(name:)`` hands out. The conversion to and from the vendored types
/// lives only here, so the projection and coordinator stay platform-neutral. It sits with the engine
/// (C1 D6) and moved with it into this target (W5 move); the Linux microVM engine has its own twin
/// (`MicroVMGateTransport`) until the two share one.
struct LinuxContainerGateTransport: HydrangeaGateTransport {
    let container: LinuxContainer
    let generationID: String

    func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        let result = try await container.setGatePolicy(Self.policy(plan))
        return HydrangeaGateApplyResult(
            supported: result.supported, registeredSubjects: result.registeredSubjects,
            mode: result.mode)
    }

    func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {
        try await container.gateEvents { batch in
            await onBatch(batch.map(Self.raw))
        }
    }

    static func policy(_ plan: HydrangeaGatePlan) -> GatePolicy {
        let mode: GateMode
        switch plan.mode {
        case .off: mode = .off
        case .observe: mode = .observe
        case .enforce: mode = .enforce
        }
        return GatePolicy(
            mode: mode,
            roots: plan.roots,
            rules: plan.rules.map {
                GateRule(
                    subjectID: $0.subjectID, read: $0.read, write: $0.write, enforce: $0.enforce,
                    path: $0.path)
            },
            bindings: plan.bindings.map {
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

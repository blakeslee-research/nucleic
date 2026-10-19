import Foundation

/// The policy a guest's gate is pushed, as the guest agent's gate RPC carries it (vendored patch
/// #21's `SetGatePolicy`): the plan's mode, roots, rules and bindings. The plan's dropped roots are
/// not pushed (the trace reads them; the kernel never sees them).
public struct HydrangeaGateWirePolicy: Sendable, Hashable {
    public let mode: WorkspaceGateMode
    public let roots: [String]
    public let rules: [HydrangeaGateRule]
    public let bindings: [HydrangeaGateBinding]

    public init(
        mode: WorkspaceGateMode, roots: [String], rules: [HydrangeaGateRule],
        bindings: [HydrangeaGateBinding]
    ) {
        self.mode = mode
        self.roots = roots
        self.rules = rules
        self.bindings = bindings
    }

    /// What `plan` pushes.
    public init(_ plan: HydrangeaGatePlan) {
        self.init(mode: plan.mode, roots: plan.roots, rules: plan.rules, bindings: plan.bindings)
    }
}

/// How one engine reaches the gate of one guest: the guest agent's two gate RPCs (vendored patch
/// #21: `SetGatePolicy` and the `GateEvents` stream), over whatever connection that engine's guest
/// agent rides (a Virtualization vsock on macOS, cloud-hypervisor's hybrid vsock socket on Linux).
/// The dialer only translates to and from its agent client's types; everything else about the
/// transport is ``HydrangeaGateGuestTransport``'s.
public protocol HydrangeaGateGuestDialer: Sendable {
    /// Replace the guest gate's policy. `supported == false` (not an error) on a kernel without
    /// the gate.
    func applyGatePolicy(_ policy: HydrangeaGateWirePolicy) async throws -> HydrangeaGateApplyResult
    /// Stream the guest gate's event batches until the guest ends the stream or the calling task
    /// is cancelled.
    func streamGateEvents(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void)
        async throws
    /// Stream the guest gate's whole record stream (vendored patch #22's `gateRecords`: event
    /// batches, resolver answers, cgroup bindings) in order. Defaulted to the event batches alone.
    func streamGateRecords(
        onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void
    ) async throws
}

/// The kernel gate transport of one guest generation, shared by every engine whose guests run the
/// gate behind a guest agent (C1 plan §5.3): the Apple-containerization engine on macOS and the
/// cloud-hypervisor microVM engine on Linux, each supplying its own ``HydrangeaGateGuestDialer``.
/// The coordinator drives every such guest through this one type.
public struct HydrangeaGateGuestTransport<Dialer: HydrangeaGateGuestDialer>: HydrangeaGateTransport {
    public let dialer: Dialer
    public let generationID: String

    public init(dialer: Dialer, generationID: String) {
        self.dialer = dialer
        self.generationID = generationID
    }

    public func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        try await dialer.applyGatePolicy(HydrangeaGateWirePolicy(plan))
    }

    public func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void)
        async throws
    {
        try await dialer.streamGateEvents(onBatch: onBatch)
    }

    public func records(onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void)
        async throws
    {
        try await dialer.streamGateRecords(onRecords: onRecords)
    }
}

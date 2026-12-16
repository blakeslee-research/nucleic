#if os(macOS)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// The engine as the macOS guest's Endpoint Security source (C4; hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md
/// §6): the guest agent's `ping` carries the `es` status and its `es-events` op drains the guest's ES
/// client, both over the agent channel the engine already holds for the VM.
///
/// `VMGuestEndpointSecurityPump` calls these from its own tasks, never from `observe`. A guest without
/// an agent, or an agent older than wire v4, has no `es` object and reads as `absent` (shell only).
extension VZWorkspaceEngine: VMGuestEndpointSecuritySource {
    /// How long one `es-events` poll may take; a drain is bounded by the guest at
    /// `maxBytes`, and the guest agent itself waits at most five seconds for its ES daemon.
    static let endpointSecurityDrainTimeout: TimeInterval = 10

    public func status(vm: String) async -> VMGuestEndpointSecurityStatus? {
        guard let client = await agentClient(name: vm) else { return nil }
        do {
            let pong = try await client.request(op: "ping", timeout: 5)
            return VMGuestEndpointSecurityStatus(pingReply: pong)
        } catch {
            if let agentError = error as? MacVMAgentError, agentError.isTransportFailure {
                await discardAgentClient(name: vm, client)
            }
            return nil
        }
    }

    public func drain(vm: String, afterSeq: UInt64, maxBytes: Int) async throws -> VMGuestEndpointSecurityDrain {
        guard let client = await agentClient(name: vm) else {
            throw MacVMAgentError.ioFailed("no guest agent for \(vm)")
        }
        do {
            let reply = try await client.request(
                op: VMGuestEndpointSecurityWire.op,
                fields: VMGuestEndpointSecurityWire.request(afterSeq: afterSeq, maxBytes: maxBytes),
                timeout: Self.endpointSecurityDrainTimeout)
            return VMGuestEndpointSecurityWire.decode(reply: reply)
        } catch {
            // A transport failure discards the channel so the next use re-probes the (possibly
            // restarted) agent; either way the pump treats a throw as a failed drain.
            if let agentError = error as? MacVMAgentError, agentError.isTransportFailure {
                await discardAgentClient(name: vm, client)
            }
            throw error
        }
    }
}
#endif

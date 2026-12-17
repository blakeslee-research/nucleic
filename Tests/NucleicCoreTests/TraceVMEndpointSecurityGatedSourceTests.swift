#if os(macOS)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import NucleicCore

/// The app's Endpoint Security source for macOS guests (C4): status always answers, drains wait while
/// the trace is off so a guest is never polled for evidence the node would discard.
@Suite("TraceIngest VM Endpoint Security gated source")
struct TraceVMEndpointSecurityGatedSourceTests {
    private actor Base: VMGuestEndpointSecuritySource {
        private(set) var statusCalls = 0
        private(set) var drainCalls = 0

        func status(vm: String) async -> VMGuestEndpointSecurityStatus? {
            statusCalls += 1
            return VMGuestEndpointSecurityStatus(
                state: .known(.active), extensionID: NucleicVMEndpointSecurity.extensionID, agentWireVersion: 4)
        }

        func drain(vm: String, afterSeq: UInt64, maxBytes: Int) async throws -> VMGuestEndpointSecurityDrain {
            drainCalls += 1
            return VMGuestEndpointSecurityDrain(
                status: VMGuestEndpointSecurityStatus(state: .known(.active), agentWireVersion: 4),
                bootID: "b", records: [], truncated: false)
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on: Bool
        init(_ on: Bool) { self.on = on }
        var value: Bool {
            get { lock.withLock { on } }
            set { lock.withLock { on = newValue } }
        }
    }

    @Test func statusAnswersWhileTheTraceIsOff() async {
        let base = Base()
        let source = NucleicVMEndpointSecurity.TraceGatedSource(base: base, isTraceOn: { false })
        let status = await source.status(vm: "dev-mac")
        #expect(status?.state == .known(.active))
        #expect(await base.statusCalls == 1)
    }

    @Test func aDrainWaitsForTheTraceAndThenReachesTheGuest() async throws {
        let base = Base()
        let flag = Flag(false)
        let source = NucleicVMEndpointSecurity.TraceGatedSource(
            base: base, isTraceOn: { flag.value }, recheck: .milliseconds(10))
        let drain = Task { try await source.drain(vm: "dev-mac", afterSeq: 0, maxBytes: 1_024) }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await base.drainCalls == 0)
        flag.value = true
        let result = try await drain.value
        #expect(result.bootID == "b")
        #expect(await base.drainCalls == 1)
    }

    @Test func aWaitingDrainEndsWhenCancelled() async {
        let base = Base()
        let source = NucleicVMEndpointSecurity.TraceGatedSource(
            base: base, isTraceOn: { false }, recheck: .milliseconds(10))
        let drain = Task { try await source.drain(vm: "dev-mac", afterSeq: 0, maxBytes: 1_024) }
        drain.cancel()
        await #expect(throws: CancellationError.self) { try await drain.value }
        #expect(await base.drainCalls == 0)
    }

    @Test func theExpectedExtensionIDIsTheGuestDaemonsBundleID() {
        // The extension ID the capability expects is host data, never an SDK literal.
        #expect(NucleicVMEndpointSecurity.extensionID == "xyz.blakeslee.hydrangea.vmagent.es")
    }
}
#endif

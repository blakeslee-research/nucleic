// The guest agent wire's version window (C4): v4 adds the Endpoint Security `es` status and the
// `es-events` op, and is additive, so the host keeps driving v3 agents (older clones and the Linux
// agents) while it speaks v4.
#if os(macOS)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspacesDarwin

@Suite("Guest agent wire version window")
struct MacVMAgentWireVersionTests {
    @Test("v3 and v4 agents are driven; anything else is refused")
    func window() {
        #expect(MacVMAgentWire.version == 4)
        #expect(MacVMAgentWire.minimumVersion == 3)
        #expect(MacVMAgentWire.accepts(3))
        #expect(MacVMAgentWire.accepts(4))
        #expect(!MacVMAgentWire.accepts(2))
        #expect(!MacVMAgentWire.accepts(5))
        #expect(!MacVMAgentWire.accepts(nil))
    }

    @Test("the es-events request line the engine sends is the pinned op and fields")
    func requestLine() throws {
        let line = MacVMAgentWire.requestLine(
            op: VMGuestEndpointSecurityWire.op,
            fields: VMGuestEndpointSecurityWire.request(afterSeq: 7, maxBytes: 4_096))
        #expect(line.last == 0x0A)
        let value = try JSONValue(parsing: line.dropLast())
        #expect(value["op"]?.stringValue == "es-events")
        #expect(value["afterSeq"]?.intValue == 7)
        #expect(value["maxBytes"]?.intValue == 4_096)
    }
}
#endif

import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

/// The module links, and the protocol vocabulary a backend speaks is the same `HydrangeaProtocol`
/// type a runtime sees: the runtime adds no second copy of `AgentEvent` or the identifiers.
@Suite struct HydrangeaRuntimeModuleTests {
    @Test func protocolVocabularyIsVisibleAlongsideTheRuntime() {
        let session = SessionID(rawValue: "s-1")
        let input = AgentInput(text: "hello")
        #expect(session.rawValue == "s-1")
        #expect(input.parts == [.text("hello")])
        #expect(BackendID.forModel("claude-opus-5-5") == .claudeCode)
    }
}

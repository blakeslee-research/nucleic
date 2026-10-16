import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

/// The kit links, and the vocabulary a plugin speaks comes from the one `HydrangeaProtocol` and
/// `HydrangeaRuntime` the host sees: the kit adds no second copy of the backend protocol or the
/// identifiers.
@Suite struct HydrangeaPluginKitModuleTests {
    @Test func runtimeAndProtocolVocabularyIsVisibleAlongsideTheKit() {
        let session = SessionID(rawValue: "s-1")
        let input = AgentInput(text: "hello")
        #expect(session.rawValue == "s-1")
        #expect(input.parts == [.text("hello")])
        #expect(BackendID.forModel("claude-opus-5-5") == .claudeCode)
    }
}

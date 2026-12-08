import Foundation
import Testing

@testable import HydrangeaProtocol

/// Every `wrapped…` fixture below is a VERBATIM reply captured from the on-device Apple
/// Foundation Model on macOS 27 beta 4 (build 26A5388g), running Nucleic's own production
/// prompts. That seed answers a plain `respond(to:)` as if it were driving a tool-calling
/// harness, so these are the shapes `ModelOutput` exists to undo. Guided generation
/// (`@Generable`) still binds its schema on the same seed, so no fixture here covers it.
@Suite("AFM output unwrapping")
struct ModelOutputTests {

    // MARK: Captured beta 4 scaffolding

    @Test func dropsPseudoToolCallThatSwallowedTheTitle() {
        // Captured: chat-name #2. The title rides inside a tool-call literal, not as prose —
        // the caller derives a name from the user's message instead.
        #expect(ModelOutput.usableText(#"Tool call: {tool: "Explore Repository Contents", args: {}}"#) == nil)
    }

    @Test func stripsToolCallPreambleAndBareLabelKeepingTheSummary() {
        // Captured: tool-summary run that emitted three tool_call lines, then a "SUMMARY:" label,
        // then the real answer. Both the calls and the bare label must go; the bullets stay.
        let wrapped = """
            tool_call: {name: "retrieve_search_summary", query: "login"}
            tool_call: {name: "retrieve_search_summary", query: "auth"}

            SUMMARY:
            - "login" was searched.
            - "auth" was searched.
            """
        #expect(ModelOutput.unwrap(wrapped) == "- \"login\" was searched.\n- \"auth\" was searched.")
    }

    // MARK: Plain replies must survive untouched

    // MARK: Envelope shapes the seed varies between generations

}

import Foundation
import HydrangeaPluginACP
import Testing

@testable import NucleicCore

/// MCP tool discovery (`ToolSearch`, grok's `search_tool`): recognized under either spelling,
/// never gated behind an approval, and rendered from its payload rather than as raw JSON.
@Suite struct ToolSearchOutputTests {

    private let payload = """
        {"results":[
          {"server":"linear","tool_name":"create_issue","description":"Create a new issue.\\nMore.",
           "score":0.87,"input_schema":{"type":"object","properties":{"title":{"type":"string"}}}},
          {"server":"linear","tool_name":"linear__list_teams","description":"List teams","score":0.4,
           "input_schema":{}},
          {"server":"slack","tool_name":"read_thread","score":0.2,"input_schema":{}}],
         "total_hidden_tools":126,"status":"ready"}
        """

    // MARK: - recognition

    @Test func discoveryIsReadOnlyAndSoNeverPrompts() {
        let input = JSONValue.object(["query": .string("linear create issue")])
        #expect(RiskClassifier.classify(toolName: "ToolSearch", input: input) == .readOnly)
        #expect(!NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: "ToolSearch"))
        // …and even with auto-approve off, `.readOnly` is the fast path the backends allow on.
        #expect(RiskClassifier.title(toolName: "ToolSearch", input: input)
            == "Find tools: linear create issue")
        #expect(RiskClassifier.detail(toolName: "ToolSearch", input: input)
            == "linear create issue")
        // `use_tool` is the contrast: unclassifiable, so outside Auto it always asks. (Auto allows
        // everything, unknown risk included.)
        #expect(RiskClassifier.classify(toolName: "use_tool", input: .object([:])) == .unknown)
        #expect(!NucleicApprovalPolicy.shouldAutoApprove(autoApprove: false, risk: .unknown))
    }

    // MARK: - output parsing

    // MARK: - display vocabulary

}

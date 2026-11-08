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

    @Test func bothGrokSpellingsNormalizeToTheCanonicalName() {
        #expect(GrokToolNames.canonical("search_tool") == "ToolSearch")
        #expect(GrokToolNames.canonical("ToolSearch") == "ToolSearch")
        #expect(
            GrokBuildBackend.normalizedTool("search_tool", input: .object(["query": .string("q")]))
                .name == "ToolSearch")
        // The tool that actually *calls* a discovered MCP tool stays unrecognized, so it keeps
        // classifying `.unknown` and surfacing for approval.
        #expect(GrokToolNames.canonical("use_tool") == nil)
        #expect(GrokBuildBackend.normalizedTool("use_tool", input: .object([:])).name == "use_tool")
    }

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

    @Test func parsesTheDocumentedResultShape() throws {
        let parsed = try #require(ToolSearchOutput.parse(JSONValue(parsing: payload)))
        #expect(parsed.entries.count == 3)
        #expect(parsed.hiddenTools == 126)
        #expect(parsed.isPartial == false)
        #expect(parsed.servers == ["linear", "slack"])
        // Qualified as `use_tool` needs it, without doubling an already-qualified name.
        #expect(parsed.entries.map(\.qualifiedName)
            == ["linear__create_issue", "linear__list_teams", "slack__read_thread"])
        #expect(parsed.summary == "3 tools · linear, slack")

        let body = parsed.displayText
        // A multi-line MCP description collapses to its first line, and the `input_schema` blobs
        // — the bulk of the raw payload — never reach the card.
        #expect(body.contains("linear__create_issue — Create a new issue."))
        #expect(!body.contains("input_schema"))
        #expect(body.contains("slack__read_thread"))
        #expect(body.contains("126 more tools not shown."))
    }

    @Test func parsesFromResultTextAndMCPContentArrays() throws {
        // The result usually arrives as JSON *text*, and sometimes wrapped in an MCP content array.
        #expect(ToolSearchOutput.parse(.string(payload))?.entries.count == 3)
        let wrapped = JSONValue.array([.object(["type": .string("text"), "text": .string(payload)])])
        #expect(ToolSearchOutput.parse(wrapped)?.entries.count == 3)
        // Anything that isn't a discovery payload falls through to the ordinary raw rendering.
        #expect(ToolSearchOutput.parse(.string("hello")) == nil)
        #expect(ToolSearchOutput.parse(.object(["status": .string("ready")])) == nil)
    }

    @Test func emptyAndPartialCatalogsReadDifferently() throws {
        let ready = try #require(ToolSearchOutput.parse(
            JSONValue(parsing: #"{"results":[],"status":"ready","total_hidden_tools":0}"#)))
        #expect(ready.summary == "No matching tools")
        #expect(ready.displayText == "No MCP tools matched.")

        let partial = try #require(ToolSearchOutput.parse(
            JSONValue(parsing: #"{"results":[],"status":"partial"}"#)))
        #expect(partial.isPartial)
        #expect(partial.summary == "No tools yet (servers still connecting)")
        #expect(partial.displayText.contains("still connecting"))
    }

    // MARK: - display vocabulary

    @Test func readsAsToolDiscoveryRatherThanAnUnknownTool() {
        let input = JSONValue.object(["query": .string("linear create issue"), "limit": .number(5)])
        #expect(SessionActivity.verb(forTool: "ToolSearch") == "Finding tools")
        #expect(SessionActivity.detail(forTool: "ToolSearch", input: input, relativeTo: nil)
            == "linear create issue")
        #expect(HeuristicSummary.actionDescription(
            ToolCall(toolCallID: "c1", name: "ToolSearch", input: input))
            == "looked for tools matching “linear create issue”")
    }
}

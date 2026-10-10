import Foundation

// The MCP and hook-program encodings of the SDK's native-gate DTOs. The DTOs moved into
// `HydrangeaRuntime` (`MCPApprovalServer.ApprovalCall`/`Reply`/`PreToolUseCall`/`PreToolUseDecision`
// are typealiases of them); how they are spelled on the wire is the app's.

extension PermissionPromptReply {
    /// The confirmed wire shape: a JSON-stringified `{behavior,…}` object placed inside an MCP text
    /// content block — `behavior`/`message`/`updatedInput`, NOT `decision`/`reason` (ADAPTERS §1.2 ✅).
    public func wireJSON() -> String {
        switch self {
        case .allow(let updatedInput):
            return JSONValue.object([
                "behavior": .string("allow"), "updatedInput": updatedInput,
            ]).canonicalString()
        case .deny(let message):
            return JSONValue.object([
                "behavior": .string("deny"), "message": .string(message),
            ]).canonicalString()
        }
    }
}

extension PreToolUseDecision {
    /// The JSON body the hook program reads (``CodexToolGate/hookScriptSource``).
    public func wireJSON() -> String {
        switch self {
        case .allow:
            return JSONValue.object(["decision": .string("allow")]).canonicalString()
        case .deny(let reason):
            return JSONValue.object([
                "decision": .string("deny"), "reason": .string(reason),
            ]).canonicalString()
        }
    }
}

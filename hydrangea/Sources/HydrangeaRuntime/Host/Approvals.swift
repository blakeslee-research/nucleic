import Foundation
import HydrangeaProtocol

// MARK: - Approvals (HYDRANGEA_RUNTIME_PORT §3.1)

/// What resolving an approval did. The first responder wins; later ones learn `.alreadyResolved`.
public enum ApprovalResolveOutcome: Sendable, Equatable {
    case resolved
    case alreadyResolved
    case unknownID
}

/// The per-session approval broker a backend's blocked waiter suspends on, and the surfaces a user
/// answers through.
public protocol HydrangeaApprovalBroker: Sendable {
    /// A remembered decision that answers this call without surfacing it, or nil.
    func cachedDecision(toolName: String, input: JSONValue) async -> ApprovalResolved?
    /// Suspend until a responder (or `cancelOutstanding`) resolves `request`. Cancelling the
    /// waiting task does not resolve it.
    func waitForDecision(_ request: ApprovalRequest) async -> ApprovalResolved
    /// Answer `id`. The first responder wins.
    func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) async
        -> ApprovalResolveOutcome
    /// Session teardown: resolve every waiter still suspended with a deny carrying `reason`.
    func cancelOutstanding(reason: String) async
    /// Every request still waiting, oldest first.
    func outstandingRequests() async -> [ApprovalRequest]
}

/// The host's approval policy: pure, and synchronous because it is consulted inline while a backend
/// classifies a call. Tool names arrive as data from the host, so the runtime never spells one.
public protocol HydrangeaApprovalPolicy: Sendable {
    func risk(toolName: String, input: JSONValue) -> Risk
    /// Calls that bypass remembered allows and auto mode: deliberate user decisions (a question,
    /// a plan review) and calls whose content must be seen individually (publishing).
    func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool
    /// The one-line summary on the approval card ("Run: rm -rf build/"). It depends on the call's
    /// input, not just the tool, so it lives here beside ``risk(toolName:input:)`` rather than on
    /// ``AdvertisedTool``. Defaulted: the shared tools' text, else the tool's name.
    func title(toolName: String, input: JSONValue) -> String
    /// The full, untruncated content the user is allowing, for the card's detail body. Defaulted:
    /// the shared tools' text, else the pretty-printed input, so nothing about a host tool is hidden.
    func detail(toolName: String, input: JSONValue) -> String
}

extension HydrangeaApprovalPolicy {
    public func title(toolName: String, input: JSONValue) -> String {
        GenericRiskClassifier.title(toolName: toolName, input: input) ?? toolName
    }

    public func detail(toolName: String, input: JSONValue) -> String {
        GenericRiskClassifier.detail(toolName: toolName, input: input)
            ?? GenericRiskClassifier.fallbackDetail(input)
    }

    /// Whether auto mode may answer this call itself: only when auto mode is on, the call needs no
    /// explicit decision, and its risk is neither destructive nor unknown.
    public func shouldAutoApprove(autoApprove: Bool, toolName: String, input: JSONValue) -> Bool {
        guard autoApprove,
            !requiresExplicitUserDecision(toolName: toolName, input: input)
        else { return false }
        let risk = risk(toolName: toolName, input: input)
        return risk != .destructive && risk != .unknown
    }
}

// MARK: - Native permission and pre-tool-use gates

/// One permission-prompt call from an agent CLI (Claude's `--permission-prompt-tool`): the tool
/// the agent wants to run and its input.
public struct PermissionPromptCall: Sendable, Equatable {
    public let toolName: String
    public let input: JSONValue
    public let toolUseID: String?

    public init(toolName: String, input: JSONValue, toolUseID: String?) {
        self.toolName = toolName
        self.input = input
        self.toolUseID = toolUseID
    }
}

/// The answer to a ``PermissionPromptCall``. The provider encoding of it is the plugin's.
public enum PermissionPromptReply: Sendable, Equatable {
    case allow(updatedInput: JSONValue)
    case deny(message: String)
}

/// One pre-tool-use hook call: the gate an agent CLI runs synchronously before a tool executes.
public struct PreToolUseCall: Sendable, Equatable {
    /// The CLI's normalized tool name.
    public let toolName: String
    /// The tool's arguments as the CLI passes them to the hook.
    public let input: JSONValue
    /// The tool call's id, the attribution key lock notes nest under.
    public let toolUseID: String?
    /// The turn's working directory, used to resolve relative paths.
    public let cwd: String?

    public init(toolName: String, input: JSONValue, toolUseID: String?, cwd: String?) {
        self.toolName = toolName
        self.input = input
        self.toolUseID = toolUseID
        self.cwd = cwd
    }
}

/// The verdict for a ``PreToolUseCall``. `deny` carries the message the model sees. A4 adds a
/// `defer` case for step-boundary pauses.
public enum PreToolUseDecision: Sendable, Equatable {
    case allow
    case deny(reason: String)
}

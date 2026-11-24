import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaVault

// The three agent tools of the credential vault (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4, §6.2.4 P5).
//
//   credentials_list(origin?)                          the entries this session may use, by handle
//   credentials_fill(handle, target, fields?, submit?) asks the broker to fill one attested element
//   credentials_request_operator(handle?, target, reason)   hands the workspace to the person
//
// There is no read, reveal, export, copy or "type this" verb, and none will be added. No input field accepts a secret, a
// username, a seed or free text, except the operator `reason`, which is the agent's own words to a person. No output field
// carries a secret, a seed, a generated code or a filled value: a fill answers with an outcome, a refusal code and the NAMES
// of the fields filled, and nothing else (no audit number: it would let the agent count the vault's events between its calls,
// other sessions' included); the list answers with what the broker returns, printed as it is: without an origin a cleaned
// label and a kind per handle and no origins, with an origin only the entries bound to it, each showing that origin alone.
// The tool adds no origin of its own. The broker is the only thing here that touches a secret, and it never returns one.
//
// Every result, error results included, is ONE text block whose JSON object is written with `"private":true` first, so its
// text starts with `VaultPrivateResult.prefix`. The SDK's event path reduces such a result to its outcome before it goes to
// another device, and reduces the three tools' call input to nothing (`VaultPrivateResult` explains where the marker is
// and is not honoured). The port the broker asks a person through is built by `VaultApprovalAdapter`, the documented way
// to obtain it.
//
// Where the cleaning is done (plan §6.2.5 P3): the label's (decision w: at most 64 characters, no control or markup
// characters) and the operator reason's (at most 160 UTF-8 bytes, no control, bidirectional, zero-width or markup characters)
// are the broker's, once, at the one place that builds what is stored or shown. The tools call the broker and clean nothing a
// second time. What the tools do check is shape: types, closed key sets (an unknown key, such as `password`, is refused, not
// ignored), a closed set of field names and length bounds on what they hand the broker.
//
// Nothing here logs. A tool that logged an input or an output would be a second place for a handle, an origin or a reason to
// leak; the broker writes the audit and the log lines, with prefixes and codes only.
//
// A session the host cannot resolve (`session` returns nil) is refused `vaultDisabled`, and the broker is not called.

package enum VaultHostTools {
    package static let listName = VaultPrivateResult.listToolName
    package static let fillName = VaultPrivateResult.fillToolName
    package static let operatorName = VaultPrivateResult.operatorToolName

    /// The tools' own refusal code for input that is not of the documented shape. Not a broker code: it is returned before
    /// the broker is called.
    package static let invalidInputReason = "invalidInput"

    /// The three tools, `approvalGated: false` (per-use approval is the broker's B9, through the host's approval port, never
    /// through the SDK's tool-call gate), `longRunning` for fill and for the operator handoff (both wait on a person or a
    /// device). Every result, error results included, is one text block whose JSON starts with `VaultPrivateResult.prefix`.
    package static func make(
        broker: VaultBroker, session: @escaping @Sendable (HostToolContext) -> VaultSessionContext?
    ) -> [HostTool] {
        [
            HostTool(
                name: listName,
                description: listDescription,
                inputSchema: listSchema,
                approvalGated: false,
                handler: { call in
                    await VaultHostTools.list(call, broker: broker, session: session)
                }),
            HostTool(
                name: fillName,
                description: fillDescription,
                inputSchema: fillSchema,
                approvalGated: false,
                longRunning: true,
                handler: { call in
                    await VaultHostTools.fill(call, broker: broker, session: session)
                }),
            HostTool(
                name: operatorName,
                description: operatorDescription,
                inputSchema: operatorSchema,
                approvalGated: false,
                longRunning: true,
                handler: { call in
                    await VaultHostTools.requestOperator(call, broker: broker, session: session)
                }),
        ]
    }

    // MARK: Handlers

    private static func list(
        _ call: HostToolCall, broker: VaultBroker,
        session: @Sendable (HostToolContext) -> VaultSessionContext?
    ) async -> HostToolResult {
        let input: ListInput
        switch ListInput.parse(call.arguments) {
        case .success(let parsed): input = parsed
        case .failure: return invalidInput()
        }
        guard let context = session(call.context) else { return refused(.vaultDisabled) }
        let items = await broker.list(origin: input.origin, in: context)
        return result(VaultToolOutput.list(items))
    }

    private static func fill(
        _ call: HostToolCall, broker: VaultBroker,
        session: @Sendable (HostToolContext) -> VaultSessionContext?
    ) async -> HostToolResult {
        let input: FillInput
        switch FillInput.parse(call.arguments) {
        case .success(let parsed): input = parsed
        case .failure: return invalidInput()
        }
        guard let context = session(call.context) else { return refused(.vaultDisabled) }
        let outcome = await broker.fill(
            handle: input.handle, target: input.target, fields: input.fields, submit: input.submit,
            in: context)
        // The breaker decides; the tool reports it, so the agent learns that every later call will be refused.
        let suspended = await broker.isSuspended(context.sessionID)
        return result(VaultToolOutput.outcome(outcome, suspended: suspended))
    }

    private static func requestOperator(
        _ call: HostToolCall, broker: VaultBroker,
        session: @Sendable (HostToolContext) -> VaultSessionContext?
    ) async -> HostToolResult {
        let input: OperatorInput
        switch OperatorInput.parse(call.arguments) {
        case .success(let parsed): input = parsed
        case .failure: return invalidInput()
        }
        guard let context = session(call.context) else { return refused(.vaultDisabled) }
        let outcome = await broker.requestOperator(
            handle: input.handle, target: input.target, reason: input.reason, in: context)
        let suspended = await broker.isSuspended(context.sessionID)
        return result(VaultToolOutput.outcome(outcome, suspended: suspended))
    }

    // MARK: Results

    private static func result(_ output: VaultToolOutput) -> HostToolResult {
        HostToolResult.text(output.text, isError: output.isError)
    }

    private static func invalidInput() -> HostToolResult {
        result(VaultToolOutput.invalidInput())
    }

    private static func refused(_ code: VaultFillRefusal) -> HostToolResult {
        result(VaultToolOutput.refused(code))
    }

    // MARK: Descriptions and schemas

    private static let listDescription =
        "Lists the stored logins this session may use, as opaque handles with a label and a kind, and whether each can be "
        + "filled now. Pass origin, the site you are on (for example https://example.com), to list only the logins for "
        + "that site; without it you get every login's label and kind but no sites. A credential's value, username and "
        + "codes are never returned, by this tool or any other: use credentials_fill to have one entered into a field."

    private static let fillDescription =
        "Asks the credential vault to enter one credential into one field of a workspace. Name the handle from "
        + "credentials_list and the workspace, and optionally the element to fill (default: the focused one). The vault "
        + "checks the page and the field itself and answers with an outcome only; the value never comes back to you. "
        + "Refusals carry a reason code. Repeated refusals for the wrong field or site suspend this session's access."

    private static let operatorDescription =
        "Hands a workspace to the person to log in themselves, when a fill is refused or a site cannot be filled. "
        + "The reason is shown to the person: keep it short and plain."

    private static let targetSchema: JSONValue = [
        "type": "object",
        "properties": [
            "workspace": ["type": "string", "description": "The workspace to fill in."],
            "ref": [
                "type": "string",
                "description": "An element reference from the workspace's accessibility dump, or \"focused\".",
            ],
        ],
        "required": ["workspace"],
        "additionalProperties": false,
    ]

    private static let listSchema: JSONValue = [
        "type": "object",
        "properties": [
            "origin": [
                "type": "string",
                "description": "The site you are on, for example https://example.com. Only logins for this site are listed.",
            ]
        ],
        "additionalProperties": false,
    ]

    private static let fillSchema: JSONValue = [
        "type": "object",
        "properties": [
            "handle": ["type": "string", "description": "A handle from credentials_list."],
            "target": targetSchema,
            "fields": [
                "type": "array",
                "items": ["type": "string", "enum": ["username", "password", "totp"]],
                "description": "What to fill; default: what the field calls for.",
            ],
            "submit": ["type": "boolean", "description": "Submit the form after a password fill; default true."],
        ],
        "required": ["handle", "target"],
        "additionalProperties": false,
    ]

    private static let operatorSchema: JSONValue = [
        "type": "object",
        "properties": [
            "handle": ["type": "string", "description": "A handle from credentials_list, when it is for a listed login."],
            "target": targetSchema,
            "reason": ["type": "string", "description": "Why the person is needed (shown to them; at most 160 bytes)."],
        ],
        "required": ["target", "reason"],
        "additionalProperties": false,
    ]
}

// MARK: - Input

/// Why an input was refused: the shape, never the value.
private struct VaultToolInputError: Error {}

private enum VaultToolInput {
    static let maximumHandleBytes = 128
    static let maximumWorkspaceBytes = 256
    static let maximumRefBytes = 256
    static let maximumOriginBytes = 2048
    /// The most of the operator `reason` the tool will pass on to be cut by the broker (160 bytes). Bounds memory only.
    static let maximumReasonBytes = 16 * 1024
    static let focusedRef = "focused"

    /// `value` must be an object with only `allowed` keys.
    static func object(_ value: JSONValue, allowing allowed: Set<String>) throws -> [String: JSONValue] {
        guard case .object(let fields) = value, fields.keys.allSatisfy(allowed.contains) else {
            throw VaultToolInputError()
        }
        return fields
    }

    /// A string within `maximumBytes` and without NUL; nil when the key is absent or null. Throws on another type.
    /// `rejectsNUL` is false only for the operator `reason`, whose control characters the broker removes.
    static func string(
        _ fields: [String: JSONValue], _ key: String, maximumBytes: Int, rejectsNUL: Bool = true
    ) throws -> String? {
        guard let value = fields[key], value != JSONValue.null else { return nil }
        guard case .string(let text) = value, text.utf8.count <= maximumBytes,
            !(rejectsNUL && text.utf8.contains(0))
        else { throw VaultToolInputError() }
        return text
    }

    static func requiredString(_ fields: [String: JSONValue], _ key: String, maximumBytes: Int) throws -> String {
        guard let text = try string(fields, key, maximumBytes: maximumBytes), !text.isEmpty else {
            throw VaultToolInputError()
        }
        return text
    }

    /// `{workspace, ref?}`; `ref` of `"focused"`, empty or absent is the focused element (nil).
    static func target(_ value: JSONValue?) throws -> VaultFillTarget {
        guard let value else { throw VaultToolInputError() }
        let fields = try object(value, allowing: ["workspace", "ref"])
        let workspace = try requiredString(fields, "workspace", maximumBytes: maximumWorkspaceBytes)
        var ref = try string(fields, "ref", maximumBytes: maximumRefBytes)
        if ref == focusedRef || ref?.isEmpty == true { ref = nil }
        return VaultFillTarget(workspaceID: workspace, ref: ref)
    }
}

private struct ListInput {
    var origin: String?

    static func parse(_ arguments: JSONValue) -> Result<ListInput, VaultToolInputError> {
        do {
            let fields = try VaultToolInput.object(arguments, allowing: ["origin"])
            var origin = try VaultToolInput.string(fields, "origin", maximumBytes: VaultToolInput.maximumOriginBytes)
            if origin?.isEmpty == true { origin = nil }
            return .success(ListInput(origin: origin))
        } catch {
            return .failure(VaultToolInputError())
        }
    }
}

private struct FillInput {
    var handle: String
    var target: VaultFillTarget
    var fields: [VaultFillField]?
    var submit: Bool?

    static func parse(_ arguments: JSONValue) -> Result<FillInput, VaultToolInputError> {
        do {
            let fields = try VaultToolInput.object(
                arguments, allowing: ["handle", "target", "fields", "submit"])
            let handle = try VaultToolInput.requiredString(
                fields, "handle", maximumBytes: VaultToolInput.maximumHandleBytes)
            let target = try VaultToolInput.target(fields["target"])
            var named: [VaultFillField]?
            if let value = fields["fields"], value != JSONValue.null {
                guard case .array(let values) = value else { throw VaultToolInputError() }
                var seen = Set<String>()
                var list: [VaultFillField] = []
                let known = [
                    VaultFillField.username.rawValue, VaultFillField.password.rawValue,
                    VaultFillField.totp.rawValue,
                ]
                for entry in values {
                    // A closed set of names: the field names the vault knows, never free text.
                    guard case .string(let name) = entry, known.contains(name) else {
                        throw VaultToolInputError()
                    }
                    if seen.insert(name).inserted { list.append(VaultFillField(rawValue: name)) }
                }
                guard !list.isEmpty else { throw VaultToolInputError() }
                named = list
            }
            var submit: Bool?
            if let value = fields["submit"], value != JSONValue.null {
                guard case .bool(let flag) = value else { throw VaultToolInputError() }
                submit = flag
            }
            return .success(FillInput(handle: handle, target: target, fields: named, submit: submit))
        } catch {
            return .failure(VaultToolInputError())
        }
    }
}

private struct OperatorInput {
    var handle: String?
    var target: VaultFillTarget
    var reason: String

    static func parse(_ arguments: JSONValue) -> Result<OperatorInput, VaultToolInputError> {
        do {
            let fields = try VaultToolInput.object(arguments, allowing: ["handle", "target", "reason"])
            var handle = try VaultToolInput.string(
                fields, "handle", maximumBytes: VaultToolInput.maximumHandleBytes)
            if handle?.isEmpty == true { handle = nil }
            let target = try VaultToolInput.target(fields["target"])
            // Not cleaned here: the broker cuts it to 160 bytes and strips it, once, before anything shows or stores it.
            // An empty reason is allowed (the broker leaves it out); a missing one is not.
            guard fields.keys.contains("reason"),
                let reason = try VaultToolInput.string(
                    fields, "reason", maximumBytes: VaultToolInput.maximumReasonBytes, rejectsNUL: false)
            else { throw VaultToolInputError() }
            return .success(OperatorInput(handle: handle, target: target, reason: reason))
        } catch {
            return .failure(VaultToolInputError())
        }
    }
}

// MARK: - Output

/// One tool result, as the text of one JSON object that starts with the marker. Built from outcomes and codes only.
private struct VaultToolOutput {
    var text: String
    var isError: Bool

    /// `{"private":true,` then the other keys, sorted. The object is never empty (`outcome` is always there).
    private static func marked(_ fields: [String: JSONValue], isError: Bool) -> VaultToolOutput {
        let body = JSONValue.object(fields).canonicalString()
        let text = VaultPrivateResult.prefix + String(body.dropFirst())
        // Defensive: the canonical text of a non-empty object starts with `{"`. If it ever did not, answer a fixed refusal
        // rather than an unmarked result.
        guard body.hasPrefix("{\""), VaultPrivateResult.isMarked(.string(text)) else {
            return VaultToolOutput(
                text: VaultPrivateResult.prefix
                    + "\"outcome\":\"refused\",\"reason\":\"\(VaultHostTools.invalidInputReason)\"}",
                isError: true)
        }
        return VaultToolOutput(text: text, isError: isError)
    }

    static func invalidInput() -> VaultToolOutput {
        marked(
            ["outcome": "refused", "reason": .string(VaultHostTools.invalidInputReason), "filled": []],
            isError: true)
    }

    static func refused(_ code: VaultFillRefusal) -> VaultToolOutput {
        marked(["outcome": "refused", "reason": .string(code.rawValue), "filled": []], isError: true)
    }

    /// The fill's and the handoff's outcome. A refusal is an outcome, not a tool failure (`isError` false).
    static func outcome(_ outcome: VaultFillOutcome, suspended: Bool) -> VaultToolOutput {
        var fields: [String: JSONValue]
        switch outcome {
        // The broker's audit sequence number stays with the broker: in a result it would let the agent count the vault's
        // events between its calls, other sessions' included.
        case .filled(let filled, _):
            fields = [
                "outcome": "filled",
                "filled": .array(filled.map { JSONValue.string($0.rawValue) }),
            ]
        case .refused(let code, _):
            fields = ["outcome": "refused", "reason": .string(code.rawValue), "filled": []]
        case .handedToOperator:
            fields = ["outcome": "handedToOperator", "filled": []]
        }
        // The breaker has suspended this session (three misfills): said once the call that tripped it answers, and by every
        // refusal after (`vaultSuspended`).
        if suspended { fields["suspended"] = true }
        return marked(fields, isError: false)
    }

    /// `credentials_list`: the broker's items exactly as it returns them: handle, kind, grant mode, the cleaned label, the
    /// masked hint and the origins the broker gives (none when no origin was asked for, the asked origin alone otherwise;
    /// the key is left out when there are none). The tool adds nothing of its own.
    static func list(_ items: [VaultListItem]) -> VaultToolOutput {
        let entries: [JSONValue] = items.map { item in
            var entry: [String: JSONValue] = [
                "handle": .string(item.handle),
                "kind": .string(item.kind),
                "grant": .string(item.grant),
                "fillable": .bool(item.fillable),
            ]
            if !item.origins.isEmpty { entry["origins"] = .array(item.origins.map { JSONValue.string($0) }) }
            if let label = item.label { entry["label"] = .string(label) }
            if let hint = item.usernameHint { entry["usernameHint"] = .string(hint) }
            if let reason = item.notFillableReason { entry["notFillableReason"] = .string(reason) }
            return .object(entry)
        }
        return marked(
            ["outcome": "listed", "count": .number(Double(items.count)), "credentials": .array(entries)],
            isError: false)
    }
}

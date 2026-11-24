import Foundation

// The private-result marker (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4 "Transcript, logs and clipboard", §6.2.4
// P5, §8 item 6).
//
// A vault tool's result (`credentials_list`, `credentials_fill`, `credentials_request_operator`) is one JSON object written
// with `"private":true` as its FIRST key, so its text starts with `VaultPrivateResult.prefix`. The marker is a key in the
// result and not a flag on the tool because an MCP result's own metadata never reaches the event path: the agent CLI reports
// the content it saw, which it passes on inside the text block. Nothing on `HostTool`, `AdvertisedTool` or the lease changes.
//
// What the SDK does with a marked result: `AgentEvent.boundedForDisplay` (DisplayContentBounding.swift), which every
// outbound sync frame and hydrangead's control replies pass events through, replaces the result with `reduced(_:)`: its
// outcome and nothing else (never a handle, a label, an origin, a username hint or a field list).
//
// WHERE THE MARKER IS HONOURED, AND WHERE IT IS DELIBERATELY NOT. The marker is honoured only where a tool's OWN result text
// sits, because content from outside (a web page's title or a text node a browser tool returns, a file's text, a search
// hit) can start with the same bytes: if any nested string could mark a payload, that content would blank another tool's
// result and plant a false outcome on every mirror and on the phone. So:
//
//   Honoured (a string that starts with `prefix` in one of these places, nothing else):
//     - a result whose content is a string (a Claude `tool_result` whose `content` is a string; the ACP adapter's
//       `toolOutput`, which joins a result's text blocks into one string; Codex's command output);
//     - a result whose content is a list of blocks (a Claude `tool_result` with block content): a TEXT block (`type` is
//       `"text"`, or absent) whose `text` starts with `prefix`;
//     - a result whose content is an object with a `content` list of blocks (the MCP tool-result shape, which the Codex
//       adapters pass through as `item.result`): the same TEXT blocks. `structuredContent` and every other member are not
//       read;
//     - a `raw` event's native payload and an `error` event's native payload: only at the TOP level, that is the payload
//       is the marked string itself or an object with a `content` list of blocks as above. An `error` event's message that
//       starts with `prefix` counts too.
//
//   Deliberately NOT honoured (the event passes through untouched and is not counted): a string nested inside a block's
//   structured data (`data`, `resource`, a block of another type); a string several levels down an object or array; an
//   object member such as `title` or `text` that is not a block of a `content` list (no adapter in this repository
//   produces an object result whose own text is a top-level member: the shapes that occur are Claude's string or block
//   list, the ACP adapter's string or the CLI's raw output, Codex's command-output string, and Codex's MCP `result` object
//   or `error` object, which holds only Codex's own message); a marker nested anywhere below the top level of a `raw` or
//   an `error` payload; a string that merely contains the marker later on, or after a leading space; a parsed
//   `"private": true` key (an unrelated tool's own `private` field must not hide its output).
//
//   STILL OPEN: an agent CLI that rewraps or truncates a vault tool's result so that none of the honoured shapes matches
//   (the text moved into a member of its own, joined with other text, cut at its start) sends it unreduced. That gap is
//   closed where the result is recorded, not on the display path: wave V4 for hydrangead's own record, V7 for the app's
//   transcript.
//
// THE TOOLS' CALL INPUT. The call events of the three vault tools carry the handle, the target (workspace, element
// reference), the origin the agent named and the operator's reason, and plan §3.4 sends tool input to a private stream too.
// `isVaultToolName(_:)` recognises the three tools by name, bare and as a tool endpoint serves them
// (`mcp__<serverName>__<tool>`; the server name is host data), and the display path reduces such a call's input to an empty
// object (DisplayContentBounding.swift). This is display content: nothing on a receiving side acts on a mirrored call's
// input (mirrors, lane replay and the transcript projections only show it; a host skips a call by the ID of its own record).
// A tool of another product that shares one of the three names has only its own call input hidden, which is acceptable.
//
// WHERE THE MARKER AND THE CALL REDUCTION ARE HONOURED IN V3, and where they are not yet:
//
//   Honoured now (every one of them goes through `AgentEvent.boundedForDisplay`):
//     - the sync wire: live `events`, `snapshot.recentEvents`, `transcriptChunk` (transcript fetches) and
//       `laneFrame.events` (`ConnectionHandler.outboundMessage` -> `HostMsg.boundingDisplayContent`);
//     - so every peer's transcript mirror (written only from fetched `transcriptChunk`s) and every standby lane mirror
//       (written only from `laneFrame.events`) holds the reduced result and the reduced call input;
//     - hydrangead's control replies (`ControlCodec.boundingDisplayContent(of:)`, e.g. `hydrangead session events`);
//     - traces, which never carried a tool result's content (a trace step names the call ID and the error flag).
//
//   NOT honoured yet:
//     - hydrangead's own session log and store (`HydrangeadSessionController.record(_:for:_:)`): V4 applies `reduced(_:)`
//       there before it files an event. No production host serves the tools before V4, so no such result exists before then.
//     - Nucleic's own transcript, its durability lane source, the mirrors it serves and its summaries (`AppStore`'s event
//       ingest): V7, which needs a public facade over this type (V7's owner question). This type is `package`.
//     - an agent CLI's own native transcript inside the workspace (Claude's session file in the container): never. It is
//       outside the SDK; it holds the result the CLI saw and the call input. That result carries no secret, but the label
//       and origins that `credentials_list` returns when asked for a site are in it.
//
// WHAT A FORGED MARKER DOES. The marker is not authenticated: any tool or MCP server whose own result text starts with
// `{"private":true,` gets its result reduced on the wire. That can only REDUCE what other devices are shown: a forging
// tool hides its own output from mirrors and control replies (and the transcript card then shows an outcome the tool chose).
// It cannot make anything visible that was hidden, and it cannot unmark a vault result. The reduced form takes only an
// identifier-like `outcome` and `reason` and a small integer `count` from the object, so a forged marker cannot smuggle text
// through the reduction either. A CLI that rewrites a tool result's text before it reports it (so the text no longer starts
// with the prefix) defeats the prefix check, and the full result then goes out unreduced (plan §6.2.9 item 8; adversarial
// item 10): the marker rests on the CLI passing text through unchanged.

/// The marker and its honouring (see the header). Pure functions; holds no state and logs nothing.
package enum VaultPrivateResult {
    /// The marker: a private result's JSON object is written with this key first, so its text starts with this prefix.
    package static let prefix = "{\"private\":true,"

    /// The most a marked object may be to be read for its outcome. A larger one becomes `bare`.
    package static let maximumObjectBytes = 16 * 1024

    /// What a marked result is reduced to when its object is too large or cannot be read: the marker and nothing else.
    /// Not itself marked (it does not start with `prefix`), so reducing it again changes nothing.
    package static let bare = "{\"private\":true}"

    /// The longest `outcome` or `reason` the reduction carries.
    private static let maximumTokenBytes = 64
    /// The largest `count` the reduction carries.
    private static let maximumCount = 1_000_000

    // MARK: The tools

    package static let listToolName = "credentials_list"
    package static let fillToolName = "credentials_fill"
    package static let operatorToolName = "credentials_request_operator"

    /// The three vault tools' bare names.
    package static let toolNames = [listToolName, fillToolName, operatorToolName]

    /// What may stand between a server's name and a tool's bare name: `__` is how a tool endpoint spells it
    /// (`mcp__<serverName>__<tool>`, `ToolServerIdentity.qualifiedName`); the others are how an agent CLI may spell a
    /// server-qualified tool. Matching more spellings only hides more call input.
    private static let nameSeparators = ["__", ".", ":", "/"]

    /// What a vault tool's call input is reduced to on the display path: nothing.
    package static let reducedCallInput = JSONValue.object([:])

    /// True when `name` is one of the three vault tools, as the call events carry it: the bare name, or the bare name after
    /// a server prefix (`mcp__hydrangea__credentials_fill`). A tool of another product with the same bare name matches too.
    package static func isVaultToolName(_ name: String) -> Bool {
        let bytes = name.utf8
        for tool in toolNames {
            if bytes.elementsEqual(tool.utf8) { return true }
            for separator in nameSeparators {
                let suffix = separator + tool
                let length = suffix.utf8.count
                if bytes.count > length, bytes.suffix(length).elementsEqual(suffix.utf8) { return true }
            }
        }
        return false
    }

    // MARK: Recognising and reducing

    /// True when `content` is a result whose own text is marked: the content itself as a string, a text block of a list of
    /// blocks, or a text block of an object's `content` list. Nothing nested deeper is read (see the header). A byte prefix
    /// check per text; other content is never parsed. A text that merely contains the marker later on is not marked.
    package static func isMarked(_ content: JSONValue) -> Bool {
        markedText(in: content) != nil
    }

    /// The result reduced to its outcome: content becomes the single text `{"private":true,"outcome":<o>}` (plus
    /// `"reason":<code>` for a refusal and `"count":<n>` for a list), read from the marked object (at most 16 KiB; a larger
    /// or unreadable one becomes `{"private":true}`). `toolCallID` and `isError` are kept. A string stays a string; any
    /// other content becomes one text block. nil when not marked.
    package static func reduced(_ result: ToolResult) -> ToolResult? {
        guard let text = markedText(in: result.content) else { return nil }
        let reducedText = reduction(of: text)
        let content: JSONValue
        if case .string = result.content {
            content = .string(reducedText)
        } else {
            content = .array([.object(["type": .string("text"), "text": .string(reducedText)])])
        }
        return ToolResult(toolCallID: result.toolCallID, content: content, isError: result.isError)
    }

    /// A `raw` event's native payload reduced: the marked text's reduction as one string, replacing the whole payload.
    /// nil unless the payload at its top level is the marked string or an MCP result object (a `content` list of blocks)
    /// with a marked text block.
    package static func reducedNative(_ native: JSONValue) -> JSONValue? {
        guard let text = markedNativeText(in: native) else { return nil }
        return .string(reduction(of: text))
    }

    /// An `error` event reduced, when its native payload is marked at its top level (`reducedNative`) or its message
    /// starts with the marker: the message becomes the reduction and a native payload becomes the reduction as a string;
    /// `recoverable` is kept. nil when not marked.
    package static func reduced(_ error: AgentError) -> AgentError? {
        let text: String
        if let native = error.native, let found = markedNativeText(in: native) {
            text = found
        } else if startsWithPrefix(error.message) {
            text = error.message
        } else {
            return nil
        }
        let reducedText = reduction(of: text)
        return AgentError(
            recoverable: error.recoverable, message: reducedText,
            native: error.native == nil ? nil : .string(reducedText))
    }

    // MARK: Reading

    /// The marked text of a tool result's content: the content itself when it is a string that starts with `prefix`; a
    /// text block of a list of blocks; a text block of the `content` list of an object. Nothing else is looked at.
    private static func markedText(in content: JSONValue) -> String? {
        switch content {
        case .string(let text):
            return startsWithPrefix(text) ? text : nil
        case .array(let blocks):
            return markedBlockText(in: blocks)
        case .object(let fields):
            guard case .array(let blocks)? = fields["content"] else { return nil }
            return markedBlockText(in: blocks)
        case .null, .bool, .number:
            return nil
        }
    }

    /// The marked text of a `raw` or `error` event's native payload: only at its top level, the string itself or an
    /// object with a `content` list of blocks. A bare list of blocks, or anything nested below, is not read.
    private static func markedNativeText(in native: JSONValue) -> String? {
        switch native {
        case .string, .object: return markedText(in: native)
        case .array, .null, .bool, .number: return nil
        }
    }

    /// The marked text among a list's text blocks: an object whose `type` is `"text"` (or absent) and whose `text` is a
    /// string that starts with `prefix`. A block of another type, a bare string in the list and a block's other members
    /// are not read. With several, the least by string order, so the choice does not depend on block order.
    private static func markedBlockText(in blocks: [JSONValue]) -> String? {
        var best: String?
        for block in blocks {
            guard case .object(let fields) = block else { continue }
            if let type = fields["type"], type != .string("text") { continue }
            guard case .string(let text)? = fields["text"], startsWithPrefix(text) else { continue }
            if let current = best, current <= text { continue }
            best = text
        }
        return best
    }

    /// UTF-8 bytes, not `hasPrefix`, which compares by canonical equivalence.
    private static func startsWithPrefix(_ text: String) -> Bool {
        text.utf8.starts(with: prefix.utf8)
    }

    /// `{"private":true,"outcome":<o>[,"reason":<code>][,"count":<n>]}`, or `bare`.
    private static func reduction(of text: String) -> String {
        guard text.utf8.count <= maximumObjectBytes,
            let value = try? JSONValue(parsing: text),
            case .object(let fields) = value,
            fields["private"] == JSONValue.bool(true),
            let outcome = token(fields["outcome"])
        else { return bare }
        // Written by hand, in a fixed order (outcome, reason, count). `token` admits no character that needs escaping.
        var out = prefix + "\"outcome\":\"" + outcome + "\""
        if let reason = token(fields["reason"]) { out += ",\"reason\":\"" + reason + "\"" }
        if case .number(let number)? = fields["count"], number == number.rounded(),
            number >= 0, number <= Double(maximumCount)
        {
            out += ",\"count\":" + String(Int(number))
        }
        return out + "}"
    }

    /// A short identifier-like string (`filled`, `originMismatch`, `vault.suspended`); nil for anything else, so a forged
    /// marker cannot carry free text through the reduction.
    private static func token(_ value: JSONValue?) -> String? {
        guard case .string(let text)? = value, !text.isEmpty, text.utf8.count <= maximumTokenBytes,
            text.utf8.allSatisfy({
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a)
                    || $0 == 0x5f || $0 == 0x2e || $0 == 0x2d
            })
        else { return nil }
        return text
    }
}

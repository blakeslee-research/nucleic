import Foundation

#if canImport(os)
import os

private let syncClientRefusalLog = Logger(subsystem: "com.nucleic", category: "sync-client")
#endif

// MARK: - Display content on the wire
//
// A frame nested deeper than `CBORValue.maximumNestingDepth` cannot be encoded, and one deep tool
// result used to make its whole message vanish: a live `events` batch dropped with its neighbours,
// a `snapshot` that never arrived, a transcript fetch that ended `internalError` at that event on
// every retry. Content that is only *shown* to the user is therefore bounded before encoding
// (`JSONValue.boundingNestingDepth`, the too-deep part sent as its JSON text). Content a receiver
// *acts on* is never altered:
//
// - An approval's `input` and a decision's `updatedInput` are what the tool will receive, and a
//   remote approver may send the input straight back (`AskUserQuestion.updatedInput`). An approval
//   too deep to send unaltered is not offered remotely at all: `approvalRequested` is withheld
//   (`HostMsg.withheldApproval`), a snapshot leaves it out of `pendingApprovals` and
//   `treePendingApprovals`, and the transcript event that records it becomes `raw` naming it (the
//   step-marker precedent: same seq, so a mirror never sees a hole). It is answered on the host.
// - A resolution keeps its id and decision kind but drops a too-deep `updatedInput`: receivers
//   only dismiss the approval by id (a resolution for an id they never saw is a no-op on both
//   apps), and nothing that receives a resolution reads its updated input.
// - Everything else that can carry free-form content toward something that executes it (a
//   client's `approvalRespond` and `sendInput`, a lane frame's step checkpoint, app requests and
//   live-view bodies) is left as it is, so its encode fails and the sender says so.
//
// Applied where frames are built (`ConnectionHandler.outboundMessage`, hydrangead's
// `ControlCodec`), so a new message kind is covered by adding its case here rather than at every
// send site. The common case costs one depth measurement per free-form value and copies nothing.

/// What bounding changed in one message, for the sender's log. Never holds content.
package struct DisplayContentReport: Sendable, Equatable {
    /// Approvals not offered remotely (left out of a snapshot, or their transcript event made
    /// `raw`), in the order met.
    package var withheldApprovals: [ApprovalRequest.Withheld] = []
    /// Resolutions sent without their too-deep `updatedInput`.
    package var strippedResolutions: [ApprovalID] = []
    /// Subtrees replaced by their JSON text across the message.
    package var replacedSubtrees = 0
    /// Tool results reduced to their outcome because they carry the private marker
    /// (`VaultPrivateResult`), counted across the message. The count only: never an id or content.
    package var reducedPrivateResults = 0
    /// Call inputs of the vault tools reduced to nothing (`VaultPrivateResult.isVaultToolName`), counted across the
    /// message. The count only: never a name, an id or content.
    package var reducedPrivateCallInputs = 0

    package init() {}

    package var isEmpty: Bool {
        withheldApprovals.isEmpty && strippedResolutions.isEmpty && replacedSubtrees == 0
            && reducedPrivateResults == 0 && reducedPrivateCallInputs == 0
    }
}

extension ApprovalRequest {
    /// An approval left out of what a remote approver is offered, named without its content.
    package struct Withheld: Sendable, Equatable {
        package let id: ApprovalID
        package let sessionID: SessionID
    }

    /// Whether this approval nests too deeply to be offered remotely unaltered: its `input` or a
    /// suggested decision's `updatedInput` is deeper than `limit`.
    package func isTooDeepToOffer(limit: Int = JSONValue.displayNestingLimit) -> Bool {
        input.nestingDepthExceeds(limit) || (suggested?.updatedInputExceeds(limit) ?? false)
    }

    fileprivate var withheld: Withheld { Withheld(id: id, sessionID: sessionID) }
}

extension Decision {
    fileprivate func updatedInputExceeds(_ limit: Int) -> Bool {
        if case .allow(let updatedInput?) = self { return updatedInput.nestingDepthExceeds(limit) }
        return false
    }
}

extension AgentEvent {
    /// This event as it may be shown on another device: tool inputs and results, error and raw
    /// native payloads bounded to `limit`; an approval too deep to offer becomes `raw` naming it;
    /// a resolution drops a too-deep `updatedInput`. Returns self when nothing needed changing.
    package func boundingDisplayContent(
        limit: Int = JSONValue.displayNestingLimit, report: inout DisplayContentReport
    ) -> AgentEvent {
        boundedForDisplay(limit: limit, report: &report) ?? self
    }

    /// nil when unchanged.
    fileprivate func boundedForDisplay(limit: Int, report: inout DisplayContentReport) -> AgentEvent? {
        func bound(_ value: JSONValue) -> JSONValue? {
            let (bounded, replaced) = value.boundingNestingDepthCountingReplacements(to: limit)
            guard replaced > 0 else { return nil }
            report.replacedSubtrees += replaced
            return bounded
        }
        // A vault tool's call input (the handle, the target, the origin the agent named, the operator's reason) is
        // private like its result (`VaultPrivateResult`): shown as nothing but the tool's name. Display content only, so
        // it is cut and not bounded; an input that is already empty is left as it is and not counted again.
        func withoutInput(_ call: ToolCall) -> ToolCall? {
            guard VaultPrivateResult.isVaultToolName(call.name),
                call.input != VaultPrivateResult.reducedCallInput
            else { return nil }
            report.reducedPrivateCallInputs += 1
            return ToolCall(
                toolCallID: call.toolCallID, name: call.name, input: VaultPrivateResult.reducedCallInput,
                parentToolCallID: call.parentToolCallID)
        }
        let kind: Kind
        switch self.kind {
        case .toolCallStarted(let call) where VaultPrivateResult.isVaultToolName(call.name):
            guard let reduced = withoutInput(call) else { return nil }
            kind = .toolCallStarted(reduced)
        case .toolCallCompleted(let call) where VaultPrivateResult.isVaultToolName(call.name):
            guard let reduced = withoutInput(call) else { return nil }
            kind = .toolCallCompleted(reduced)
        case .toolCallStarted(let call):
            guard let input = bound(call.input) else { return nil }
            kind = .toolCallStarted(ToolCall(
                toolCallID: call.toolCallID, name: call.name, input: input,
                parentToolCallID: call.parentToolCallID))
        case .toolCallCompleted(let call):
            guard let input = bound(call.input) else { return nil }
            kind = .toolCallCompleted(ToolCall(
                toolCallID: call.toolCallID, name: call.name, input: input,
                parentToolCallID: call.parentToolCallID))
        case .toolResult(let original):
            // A vault tool's result is displayed as its outcome only (`VaultPrivateResult`, the private
            // marker). A result that is already reduced is left as it is and not counted again.
            var result = original
            var changed = false
            if let reduced = VaultPrivateResult.reduced(original), reduced != original {
                report.reducedPrivateResults += 1
                result = reduced
                changed = true
            }
            if let content = bound(result.content) {
                result = ToolResult(
                    toolCallID: result.toolCallID, content: content, isError: result.isError)
                changed = true
            }
            guard changed else { return nil }
            kind = .toolResult(result)
        case .error(let original):
            // A marked result can ride in an error's message, or at the top level of its native payload
            // (`VaultPrivateResult`; a marker nested deeper is ignored): reduced the same way, then bounded. An error that is already reduced is left as it is and not counted again.
            var error = original
            var changed = false
            if let reduced = VaultPrivateResult.reduced(original), reduced != original {
                report.reducedPrivateResults += 1
                error = reduced
                changed = true
            }
            if let native = error.native, let bounded = bound(native) {
                error = AgentError(recoverable: error.recoverable, message: error.message, native: bounded)
                changed = true
            }
            guard changed else { return nil }
            kind = .error(error)
        case .raw(let original):
            // The same for a raw native payload, only when it is marked at its top level (the marked string, or an MCP
            // result object with a marked text block): a marker nested deeper does not mark it.
            var raw = original
            var changed = false
            if let reduced = VaultPrivateResult.reducedNative(original.native), reduced != original.native {
                report.reducedPrivateResults += 1
                raw = Raw(native: reduced)
                changed = true
            }
            if let native = bound(raw.native) {
                raw = Raw(native: native)
                changed = true
            }
            guard changed else { return nil }
            kind = .raw(raw)
        case .approvalRequested(let request):
            guard request.isTooDeepToOffer(limit: limit) else { return nil }
            report.withheldApprovals.append(request.withheld)
            kind = .raw(Raw(native: .object([
                "type": .string(self.kind.tag),
                "approvalID": .string(request.id.rawValue),
                "toolName": .string(request.toolName),
                "title": .string(request.title),
                "withheld": .string(ApprovalRequest.withheldReason),
            ])))
        case .approvalResolved(let resolved):
            guard let stripped = resolved.strippingDeepUpdatedInput(limit: limit) else { return nil }
            report.strippedResolutions.append(resolved.id)
            kind = .approvalResolved(stripped)
        default:
            return nil
        }
        return replacingKind(kind)
    }
}

extension ApprovalRequest {
    /// Why an approval was not offered remotely, as logs and its `raw` transcript stand-in say it.
    package static let withheldReason =
        "input nested too deeply to offer remotely; answer it on the host"
}

extension ApprovalResolved {
    /// This resolution without its `updatedInput`, when that nests deeper than `limit`; nil when
    /// it can go as it is.
    fileprivate func strippingDeepUpdatedInput(limit: Int) -> ApprovalResolved? {
        guard decision.updatedInputExceeds(limit) else { return nil }
        return ApprovalResolved(
            id: id, decision: .allow(updatedInput: nil), decidedBy: decidedBy, decidedAt: decidedAt)
    }
}

extension AgentEvent {
    /// `events` bounded for display; nil when none changed (so the caller keeps its array).
    package static func boundingDisplayContent(
        of events: [AgentEvent], limit: Int = JSONValue.displayNestingLimit,
        report: inout DisplayContentReport
    ) -> [AgentEvent]? {
        var rebuilt: [AgentEvent]?
        for index in events.indices {
            guard let bounded = events[index].boundedForDisplay(limit: limit, report: &report)
            else { continue }
            if rebuilt == nil { rebuilt = events }
            rebuilt![index] = bounded
        }
        return rebuilt
    }
}

extension HostMsg {
    /// This message with its display content bounded (see the top of this file), and what that
    /// changed. Messages that carry no free-form content are returned as they are without being
    /// looked into. A `.approvalRequested` too deep to offer is returned unchanged: the sender
    /// withholds it (`withheldApproval`).
    package func boundingDisplayContent(
        limit: Int = JSONValue.displayNestingLimit
    ) -> (message: HostMsg, report: DisplayContentReport) {
        var report = DisplayContentReport()
        switch self {
        case .events(let batch):
            guard let events = AgentEvent.boundingDisplayContent(
                of: batch.events, limit: limit, report: &report)
            else { return (self, report) }
            return (.events(EventBatch(sessionID: batch.sessionID, events: events)), report)

        case .snapshot(let snapshot):
            let events = AgentEvent.boundingDisplayContent(
                of: snapshot.recentEvents, limit: limit, report: &report)
            let pending = Self.offerable(snapshot.pendingApprovals, limit: limit, report: &report)
            var tree: [ApprovalRequest]?
            if let treeApprovals = snapshot.treePendingApprovals {
                tree = Self.offerable(treeApprovals, limit: limit, report: &report)
            }
            guard events != nil || pending != nil || tree != nil else { return (self, report) }
            return (.snapshot(SessionSnapshot(
                summary: snapshot.summary, recentEvents: events ?? snapshot.recentEvents,
                pendingApprovals: pending ?? snapshot.pendingApprovals, cursor: snapshot.cursor,
                toolSummaries: snapshot.toolSummaries,
                treePendingApprovals: tree ?? snapshot.treePendingApprovals)), report)

        case .approvalResolved(let resolved):
            guard let stripped = resolved.strippingDeepUpdatedInput(limit: limit) else {
                return (self, report)
            }
            report.strippedResolutions.append(resolved.id)
            return (.approvalResolved(stripped), report)

        case .transcriptChunk(let chunk):
            guard let events = AgentEvent.boundingDisplayContent(
                of: chunk.events, limit: limit, report: &report)
            else { return (self, report) }
            return (.transcriptChunk(TranscriptChunk(
                requestID: chunk.requestID, sessionID: chunk.sessionID,
                batchIndex: chunk.batchIndex, events: events)), report)

        case .laneFrame(let frame):
            // Only the transcript events: the step checkpoint is what a standby resumes from.
            guard let original = frame.events,
                  let events = AgentEvent.boundingDisplayContent(
                    of: original, limit: limit, report: &report)
            else { return (self, report) }
            return (.laneFrame(LaneFrame(
                subject: frame.subject, epoch: frame.epoch, frameSeq: frame.frameSeq,
                ownerGeneration: frame.ownerGeneration, sealedOps: frame.sealedOps,
                keyGeneration: frame.keyGeneration, opSeqRange: frame.opSeqRange, events: events,
                revert: frame.revert, checkpoint: frame.checkpoint, nativeCut: frame.nativeCut,
                checkpointLaneOpSeq: frame.checkpointLaneOpSeq,
                checkpointTranscriptSeq: frame.checkpointTranscriptSeq, reset: frame.reset,
                end: frame.end, traceTail: frame.traceTail)), report)

        default:
            return (self, report)
        }
    }

    /// The approval this message offers, when it is too deep to offer remotely: such a message is
    /// not sent (`ApprovalRequest.withheldReason`).
    package func withheldApproval(
        limit: Int = JSONValue.displayNestingLimit
    ) -> ApprovalRequest.Withheld? {
        guard case .approvalRequested(let request) = self, request.isTooDeepToOffer(limit: limit)
        else { return nil }
        return request.withheld
    }

    /// `approvals` without those too deep to offer; nil when every one can be offered.
    private static func offerable(
        _ approvals: [ApprovalRequest], limit: Int, report: inout DisplayContentReport
    ) -> [ApprovalRequest]? {
        guard approvals.contains(where: { $0.isTooDeepToOffer(limit: limit) }) else { return nil }
        return approvals.filter { request in
            guard request.isTooDeepToOffer(limit: limit) else { return true }
            report.withheldApprovals.append(request.withheld)
            return false
        }
    }
}

// MARK: - Logging refused frames

/// The log lines for frames a side refused to send or could not decode: one per distinct
/// (direction, kind, subject, reason) on a connection, at most `maxLines`, then a single line
/// saying the rest are not logged, so a stuck session cannot flood the log. Lines name the
/// message kind, its session or approval, and the reason, never content. Not thread-safe: the
/// owner (an actor) holds one per connection.
package struct WireRefusalLog: Sendable {
    package static let maxLines = 16
    package static let suppressedLine =
        "further refused or undecodable frames on this connection are not logged"

    private var seen: Set<String> = []
    private var suppressed = false
    /// The last line admitted. Read by tests.
    package private(set) var lastLine: String?
    /// How many lines were admitted. Read by tests.
    package private(set) var admittedCount = 0

    package init() {}

    /// `line` if its `key` was not logged before on this connection and the cap is not reached,
    /// the suppression line once the cap is reached, else nil.
    package mutating func admit(_ line: String, key: String) -> String? {
        guard !seen.contains(key) else { return nil }
        if seen.count >= Self.maxLines {
            guard !suppressed else { return nil }
            suppressed = true
            return note(Self.suppressedLine)
        }
        seen.insert(key)
        return note(line)
    }

    private mutating func note(_ line: String) -> String {
        lastLine = line
        admittedCount += 1
        return line
    }

    /// Writes an admitted line to the `sync-client` log (`SyncClient` has no logger of its own;
    /// where `os` is unavailable the line is kept only in `lastLine`).
    package static func emitSyncClientLine(_ line: String) {
        #if canImport(os)
        syncClientRefusalLog.notice("\(line, privacy: .public)")
        #endif
    }

    // MARK: Reasons (never the content: an `EncodingError` carries the value, a `DecodingError`
    // a coding path whose keys may be content, so neither is printed)

    /// Why an encode or seal failed.
    package static func encodeReason(_ error: any Error) -> String {
        if case EncodingError.invalidValue(_, let context) = error,
           context.debugDescription.contains("nest deeper than")
        {
            return "nested deeper than \(CBORValue.maximumNestingDepth) levels"
        }
        // `CBOREncoder` wraps its private nesting error at the top level; should one ever escape
        // unwrapped (from a nested container's own resolve), it is still the same reason.
        if String(describing: type(of: error)) == "CBORNestingTooDeep" {
            return "nested deeper than \(CBORValue.maximumNestingDepth) levels"
        }
        if error is EncodingError { return "not encodable (EncodingError)" }
        return "not sealed (\(type(of: error)))"
    }

    /// Why an inbound frame could not be decoded.
    package static func decodeReason(_ error: any Error) -> String {
        if let parse = error as? CBORParseError {
            switch parse {
            case .nestingTooDeep: return "nested deeper than \(CBORValue.maximumNestingDepth) levels"
            case .truncated: return "malformed CBOR (truncated)"
            case .unsupportedAdditionalInfo: return "malformed CBOR (unsupported item)"
            case .indefiniteLengthUnsupported: return "malformed CBOR (indefinite length)"
            case .invalidUTF8: return "malformed CBOR (invalid UTF-8)"
            case .trailingBytes: return "malformed CBOR (trailing bytes)"
            }
        }
        if let decoding = error as? DecodingError {
            switch decoding {
            case .typeMismatch: return "not decodable (type mismatch)"
            case .valueNotFound: return "not decodable (value not found)"
            case .keyNotFound: return "not decodable (key not found)"
            case .dataCorrupted: return "not decodable (data corrupted)"
            @unknown default: return "not decodable (DecodingError)"
            }
        }
        return "not opened (\(type(of: error)))"
    }

    /// " session=<first 8>" / " approval=<id>" for a log line, or "".
    package static func subject(session: SessionID?, approval: ApprovalID? = nil) -> String {
        var out = ""
        if let session { out += " session=\(session.rawValue.prefix(8))" }
        if let approval { out += " approval=\(approval.rawValue)" }
        return out
    }

    /// An enum case's name, never its payload.
    package static func caseName(_ value: Any) -> String {
        Mirror(reflecting: value).children.first?.label ?? String(describing: value)
    }
}

extension HostMsg {
    /// The session (and approval) a refused frame of this kind concerns, for a log line.
    package var refusalSubject: String {
        switch self {
        case .events(let batch): WireRefusalLog.subject(session: batch.sessionID)
        case .snapshot(let snapshot): WireRefusalLog.subject(session: snapshot.summary.sessionID)
        case .approvalRequested(let request):
            WireRefusalLog.subject(session: request.sessionID, approval: request.id)
        case .approvalResolved(let resolved): WireRefusalLog.subject(session: nil, approval: resolved.id)
        case .transcriptChunk(let chunk): WireRefusalLog.subject(session: chunk.sessionID)
        case .toolSummaries(let batch): WireRefusalLog.subject(session: batch.sessionID)
        default: ""
        }
    }
}

extension ClientMsg {
    /// The session (and approval) a refused frame of this kind concerns, for a log line.
    package var refusalSubject: String {
        switch self {
        case .subscribe(let subscribe): WireRefusalLog.subject(session: subscribe.sessionID)
        case .unsubscribe(let id), .stopBackgroundWatches(let id), .releaseLocks(let id):
            WireRefusalLog.subject(session: id)
        case .approvalRespond(let id, _): WireRefusalLog.subject(session: nil, approval: id)
        case .sendInput(let id, _), .interrupt(let id, _), .skipToolCall(let id, _),
             .revert(let id, _):
            WireRefusalLog.subject(session: id)
        default: ""
        }
    }
}

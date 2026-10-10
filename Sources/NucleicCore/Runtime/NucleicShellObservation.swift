import Foundation

// The shell-event wire shape for the SDK's `ShellObservation` (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
// §7.3). The SDK port carries a shell event as its wire JSON because the schema is still the app's:
// `MCPApprovalServer.ShellReportCall` is what the `/shell-event` route decodes a hydrashell batch
// into. These two conversions are exact inverses over the events `parseShellBatch` can produce, so a
// call that crosses the port and comes back is the call that went in. The envelope fields a batch
// carries once (session, shell, environment) ride on each event so one event stands alone.

extension MCPApprovalServer.ShellReportCall {
    /// This event in the port's wire shape.
    public var observation: ShellObservation { ShellObservation(event: wireEvent()) }

    func wireEvent() -> JSONValue {
        var event: [String: JSONValue] = [:]
        func number(_ value: Int) -> JSONValue { .number(Double(value)) }
        func strings(_ values: [String]) -> JSONValue { .array(values.map(JSONValue.string)) }
        func slot(_ slot: HydrashellPipelineSlot?) -> JSONValue? {
            slot.map {
                .object(["id": number($0.id), "index": number($0.index), "len": number($0.length)])
            }
        }

        switch kind {
        case .exec(let argv, let cwd, let exitCode, let durationMs, let pipeline):
            event["kind"] = .string("exec")
            event["argv"] = strings(argv)
            event["cwd"] = .string(cwd)
            event["exitCode"] = number(exitCode)
            if let durationMs { event["durationMs"] = number(durationMs) }
            if let pipeline = slot(pipeline) { event["pipeline"] = pipeline }
        case .execStart(let argv, let cwd, let elapsedMs, let pipeline):
            event["kind"] = .string("exec-start")
            event["argv"] = strings(argv)
            event["cwd"] = .string(cwd)
            event["elapsedMs"] = number(elapsedMs)
            if let pipeline = slot(pipeline) { event["pipeline"] = pipeline }
        case .cd(let from, let to):
            event["kind"] = .string("cd")
            event["from"] = .string(from)
            event["to"] = .string(to)
        case .export(let op, let names):
            event["kind"] = .string("export")
            event["op"] = .string(op)
            event["names"] = strings(names)
        case .redirect(let op, let fd, let target, let bytes, let truncated, let hash, let preview):
            event["kind"] = .string("redirect")
            event["op"] = .string(op)
            event["fd"] = number(fd)
            if let target { event["target"] = .string(target) }
            event["bytes"] = number(bytes)
            event["truncated"] = .bool(truncated)
            event["hash"] = .string(hash)
            event["previewB64"] = .string(preview)
        case .cmdsub(let bytes, let truncated, let hash, let preview):
            event["kind"] = .string("cmdsub")
            event["bytes"] = number(bytes)
            event["truncated"] = .bool(truncated)
            event["hash"] = .string(hash)
            event["previewB64"] = .string(preview)
        case .pipe(
            let pipelineID, let fromIndex, let toIndex, let fromText, let toText, let bytes,
            let truncated, let hash, let preview):
            event["kind"] = .string("pipe")
            event["pipelineId"] = number(pipelineID)
            event["fromIndex"] = number(fromIndex)
            event["toIndex"] = number(toIndex)
            event["fromText"] = .string(fromText)
            event["toText"] = .string(toText)
            event["bytes"] = number(bytes)
            event["truncated"] = .bool(truncated)
            event["hash"] = .string(hash)
            event["previewB64"] = .string(preview)
        case .fallback(let reason, let input):
            event["kind"] = .string("fallback")
            event["reason"] = .string(reason)
            event["input"] = .string(input)
        case .policy(let lever, let value, let action, let note):
            event["kind"] = .string("policy")
            event["lever"] = .string(lever)
            event["value"] = .string(value)
            event["action"] = .string(action)
            event["note"] = .string(note)
        case .dropped(let count):
            event["kind"] = .string("dropped")
            event["count"] = number(count)
        }

        if let sessionID { event["sessionId"] = .string(sessionID) }
        if let shellID { event["shellId"] = .string(shellID) }
        if let execToken { event["token"] = number(execToken) }
        if let environment {
            event["environmentKind"] = .string(environment.kind.rawValue)
            event["environmentId"] = .string(environment.id)
            event["environmentLabel"] = .string(environment.label)
        }
        return .object(event)
    }
}

extension ShellObservation {
    /// The call this observation carries, or nil when its kind is unknown or a required field is
    /// missing (the same events `parseShellBatch` skips).
    func shellReportCall() -> MCPApprovalServer.ShellReportCall? {
        var envelope: [String: JSONValue] = [
            "type": .string("shell-batch"),
            "events": .array([event]),
        ]
        for key in ["sessionId", "shellId", "environmentKind", "environmentId", "environmentLabel"] {
            if let value = event[key] { envelope[key] = value }
        }
        return MCPApprovalServer.parseShellBatch(.object(envelope)).first
    }
}

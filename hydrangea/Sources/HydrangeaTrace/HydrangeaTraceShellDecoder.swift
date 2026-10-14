import Foundation
import HydrangeaProtocol

/// Decodes a shell observation (the instrumented shell's wire event, as the runtime port's
/// `ShellObservation.event` carries it) into trace bodies (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md
/// §1.2). The keys are the shell's wire keys, the ones the host's `wireEvent()` writes:
/// `kind`, `argv`, `cwd`, `exitCode`, `durationMs`, `pipeline{id,index,len}`, `from`, `to`, `op`,
/// `names`, `fd`, `target`, `bytes`, `truncated`, `hash`, `previewB64`, `pipelineId`, `fromIndex`,
/// `toIndex`, `fromText`, `toText`, `reason`, `input`, `lever`, `value`, `action`, `note`, `count`,
/// and the envelope's `sessionId`, `shellId`, `token`, `environmentKind`, `environmentId`.
///
/// Stateful only in the shell's working directory, tracked per shell id from `exec` and `cd`
/// events, so a relative redirect target can be resolved before its scope is classified.
public struct HydrangeaTraceShellDecoder: Sendable {
    public struct Decoded: Sendable, Equatable {
        public let shellID: String
        public let environment: HydrangeaTraceEnvironmentRef?
        public let bodies: [HydrangeaTraceBody]
    }

    private var cwdByShell: [String: String] = [:]

    public init() {}

    /// The bodies one event records: none for an `exec-start` (its completion is recorded) or an
    /// unknown kind; a `shellActivity` plus a weak `fileWrite(op: redirect)` for an output redirect
    /// to a file. The write's scope is `unknown` here; the caller classifies it against its layout.
    public mutating func decode(_ event: JSONValue) -> Decoded? {
        guard case .object(let fields) = event, let kind = fields["kind"]?.stringValue else {
            return nil
        }
        let shellID = fields["shellId"]?.stringValue ?? ""
        let environment = Self.environment(
            kind: fields["environmentKind"]?.stringValue, id: fields["environmentId"]?.stringValue)
        func string(_ key: String) -> String? { fields[key]?.stringValue }
        func int(_ key: String) -> Int? { fields[key]?.numberValue.map { Int($0) } }
        func strings(_ key: String) -> [String]? {
            guard case .array(let values)? = fields[key] else { return nil }
            return values.compactMap(\.stringValue)
        }
        func payload() -> HydrangeaTracePayload? {
            guard let bytes = int("bytes"), let hash = string("hash") else { return nil }
            let decoded = string("previewB64").flatMap { Data(base64Encoded: $0) }
            return Self.payload(
                bytes: bytes, hash: hash, truncated: fields["truncated"]?.boolValue ?? false,
                previewBytes: decoded)
        }
        func activity(
            _ activity: HydrangeaTraceShellActivity.Activity, from: String? = nil,
            to: String? = nil, op: String? = nil, names: [String]? = nil, fd: Int? = nil,
            target: String? = nil, pipelineID: Int? = nil, fromIndex: Int? = nil,
            toIndex: Int? = nil, fromText: String? = nil, toText: String? = nil,
            reason: String? = nil, input: String? = nil, lever: String? = nil,
            value: String? = nil, action: String? = nil, note: String? = nil,
            payload: HydrangeaTracePayload? = nil
        ) -> HydrangeaTraceBody {
            .shellActivity(HydrangeaTraceShellActivity(
                activity: .known(activity), shellID: shellID, from: from, to: to, op: op,
                names: names, fd: fd, target: target, pipelineID: pipelineID,
                fromIndex: fromIndex, toIndex: toIndex, fromText: fromText, toText: toText,
                reason: reason, input: input, lever: lever, value: value, action: action,
                note: note, payload: payload))
        }

        var bodies: [HydrangeaTraceBody] = []
        switch kind {
        case "exec":
            guard let argv = strings("argv"), let cwd = string("cwd") else { return nil }
            cwdByShell[shellID] = cwd
            var slot: HydrangeaTracePipelineSlot?
            if case .object(let p)? = fields["pipeline"], let id = p["id"]?.intValue,
                let index = p["index"]?.intValue, let length = p["len"]?.intValue
            {
                slot = HydrangeaTracePipelineSlot(id: id, index: index, length: length)
            }
            bodies = [.shellCommand(HydrangeaTraceShellCommand(
                argv: argv, cwd: cwd, exitCode: int("exitCode"), durationMs: int("durationMs"),
                pipeline: slot, shellID: shellID))]
        case "exec-start":
            if let cwd = string("cwd") { cwdByShell[shellID] = cwd }
            return Decoded(shellID: shellID, environment: environment, bodies: [])
        case "cd":
            guard let from = string("from"), let to = string("to") else { return nil }
            cwdByShell[shellID] = to
            bodies = [activity(.cd, from: from, to: to)]
        case "export":
            guard let op = string("op"), let names = strings("names") else { return nil }
            bodies = [activity(.export, op: op, names: names)]
        case "redirect":
            guard let op = string("op"), let fd = int("fd") else { return nil }
            let target = string("target")
            bodies = [activity(.redirect, op: op, fd: fd, target: target, payload: payload())]
            if let target, Self.isOutputRedirect(op), !target.hasPrefix("/dev/") {
                bodies.append(.fileWrite(HydrangeaTraceFileWrite(
                    path: resolve(target, shellID: shellID), op: .known(.redirect),
                    scope: .known(.unknown))))
            }
        case "cmdsub":
            bodies = [activity(.substitution, payload: payload())]
        case "pipe":
            guard let pipelineID = int("pipelineId"), let fromIndex = int("fromIndex"),
                let toIndex = int("toIndex")
            else { return nil }
            bodies = [activity(
                .pipe, pipelineID: pipelineID, fromIndex: fromIndex, toIndex: toIndex,
                fromText: string("fromText") ?? "", toText: string("toText") ?? "",
                payload: payload())]
        case "fallback":
            guard let reason = string("reason"), let input = string("input") else { return nil }
            bodies = [activity(.fallback, reason: reason, input: input)]
        case "policy":
            guard let lever = string("lever"), let value = string("value"),
                let action = string("action")
            else { return nil }
            bodies = [activity(
                .policy, lever: lever, value: value, action: action, note: string("note") ?? "")]
        case "dropped":
            bodies = [.gap(HydrangeaTraceGap(
                source: .known(.shell), reason: .known(.shellDropped),
                count: int("count").map { UInt64(max($0, 0)) }))]
        default:
            return nil
        }
        return Decoded(shellID: shellID, environment: environment, bodies: bodies)
    }

    /// The shell's environment kinds as the trace spells them. The agent container is a container;
    /// an app-scoped origin has no session trace and maps to nil.
    public static func environment(kind: String?, id: String?) -> HydrangeaTraceEnvironmentRef? {
        guard let kind, let id else { return nil }
        switch kind {
        case "agent", "container": return HydrangeaTraceEnvironmentRef(.container, id: id)
        case "linux-vm": return HydrangeaTraceEnvironmentRef(.linuxVM, id: id)
        case "mac-vm": return HydrangeaTraceEnvironmentRef(.macVM, id: id)
        case "host": return HydrangeaTraceEnvironmentRef(.host, id: id)
        case "app": return nil
        default: return HydrangeaTraceEnvironmentRef(kind: .unknown(kind), id: id)
        }
    }

    /// `>`, `>>`, `2>`, `&>`, `>|`: anything that writes. `<`, `<<<` read.
    static func isOutputRedirect(_ op: String) -> Bool { op.contains(">") }

    /// A payload with its preview capped at ``HydrangeaTracePayload/maxPreviewBytes`` on a UTF-8
    /// boundary; cutting it marks the payload truncated.
    public static func payload(
        bytes: Int, hash: String, truncated: Bool, previewBytes: Data?
    ) -> HydrangeaTracePayload {
        guard let previewBytes, !previewBytes.isEmpty else {
            return HydrangeaTracePayload(bytes: bytes, hash: hash, truncated: truncated, preview: nil)
        }
        let (preview, cut) = capped(String(decoding: previewBytes, as: UTF8.self))
        return HydrangeaTracePayload(
            bytes: bytes, hash: hash, truncated: truncated || cut, preview: preview)
    }

    static func capped(_ text: String) -> (String, Bool) {
        guard text.utf8.count > HydrangeaTracePayload.maxPreviewBytes else { return (text, false) }
        var out = ""
        var used = 0
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            guard used + size <= HydrangeaTracePayload.maxPreviewBytes else { break }
            out.unicodeScalars.append(scalar)
            used += size
        }
        return (out, true)
    }

    private func resolve(_ target: String, shellID: String) -> String {
        guard !target.hasPrefix("/"), let cwd = cwdByShell[shellID] else { return target }
        return (cwd.hasSuffix("/") ? cwd : cwd + "/") + target
    }
}

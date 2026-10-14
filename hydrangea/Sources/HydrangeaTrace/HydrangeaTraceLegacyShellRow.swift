import Foundation
import HydrangeaProtocol

/// One row of the host's legacy shell-event table, mirroring its frozen columns
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.8). Foundation-only, so the import port can hand
/// rows over without the host's database types. Codes with the column names as keys.
public struct HydrangeaTraceLegacyShellRow: Sendable, Hashable, Codable {
    public let id: Int64
    public let sessionID: String
    public let launchID: String
    /// The row's `at`, as ms since 1970.
    public let atMs: UInt64
    public let envKind: String
    public let envID: String
    public let envLabel: String
    public let shellID: String
    public let kind: String
    public let summary: String
    public let detail: String?
    /// The structured facts as JSON: one frozen case label wrapping its fields.
    public let details: String
    public let preview: String?
    public let bytes: Int?
    public let truncated: Bool
    public let hash: String?

    public init(
        id: Int64, sessionID: String, launchID: String, atMs: UInt64, envKind: String,
        envID: String, envLabel: String, shellID: String, kind: String, summary: String,
        detail: String?, details: String, preview: String?, bytes: Int?, truncated: Bool,
        hash: String?
    ) {
        self.id = id
        self.sessionID = sessionID
        self.launchID = launchID
        self.atMs = atMs
        self.envKind = envKind
        self.envID = envID
        self.envLabel = envLabel
        self.shellID = shellID
        self.kind = kind
        self.summary = summary
        self.detail = detail
        self.details = details
        self.preview = preview
        self.bytes = bytes
        self.truncated = truncated
        self.hash = hash
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case sessionID = "session_id"
        case launchID = "launch_id"
        case atMs = "at_ms"
        case envKind = "env_kind"
        case envID = "env_id"
        case envLabel = "env_label"
        case shellID = "shell_id"
        case kind, summary, detail, details, preview, bytes, truncated, hash
    }
}

/// Converts legacy rows into trace events (§3.8). Pure.
///
/// Imported events take `generation 0` and `seq = row id`, `source: legacy`, an unplaced step
/// (`phase: unknown, basis: legacy`) and unknown coverage. Each frozen `details` case maps to a body:
/// `command` → `shellCommand`; `directory`, `environment`, `redirect`, `substitution`, `pipe`,
/// `fallback`, `policy` → `shellActivity`; `dropped` → `gap`; `kernel` → `processExec`,
/// `fileWrite`, `networkConnect` or `credentialRead` by its `gate`, carrying `verdict` and
/// `sourceSeq = guestSeq`. A kernel gate kind with no body (`mount`, or one added later) is kept
/// as an unknown-typed body with its fields, so nothing the row said is lost. An undecodable row,
/// or one from an app-scoped origin (no session environment), is skipped and counted.
public enum HydrangeaTraceLegacyConverter {
    public static let legacyKernelType = "legacyKernel"

    public static func convert(
        _ rows: [HydrangeaTraceLegacyShellRow], host: String
    ) -> (events: [HydrangeaTraceEvent], skipped: Int) {
        var events: [HydrangeaTraceEvent] = []
        var skipped = 0
        for row in rows {
            if let event = event(from: row, host: host) {
                events.append(event)
            } else {
                skipped += 1
            }
        }
        return (events, skipped)
    }

    public static func event(
        from row: HydrangeaTraceLegacyShellRow, host: String
    ) -> HydrangeaTraceEvent? {
        guard row.id > 0,
            let environment = HydrangeaTraceShellDecoder.environment(
                kind: row.envKind, id: row.envID),
            let wrapper = try? ProtocolJSON.decode(
                [String: HydrangeaTraceRawJSON].self, from: Data(row.details.utf8)),
            wrapper.count == 1, let (label, inner) = wrapper.first,
            case .object(let f) = inner
        else { return nil }

        func string(_ key: String) -> String? { f[key]?.stringValue }
        func int(_ key: String) -> Int? {
            switch f[key] {
            case .int(let value)?: Int(exactly: value)
            case .uint(let value)?: Int(exactly: value)
            case .double(let value)?: Int(exactly: value)
            default: nil
            }
        }
        func uint64(_ key: String) -> UInt64? { int(key).flatMap { UInt64(exactly: $0) } }
        func strings(_ key: String) -> [String]? {
            guard case .array(let values)? = f[key] else { return nil }
            return values.compactMap(\.stringValue)
        }
        let payload: HydrangeaTracePayload? = row.bytes.map { bytes in
            HydrangeaTraceShellDecoder.payload(
                bytes: bytes, hash: row.hash ?? "", truncated: row.truncated,
                previewBytes: row.preview.map { Data($0.utf8) })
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
                activity: .known(activity), shellID: row.shellID, from: from, to: to, op: op,
                names: names, fd: fd, target: target, pipelineID: pipelineID,
                fromIndex: fromIndex, toIndex: toIndex, fromText: fromText, toText: toText,
                reason: reason, input: input, lever: lever, value: value, action: action,
                note: note, payload: payload))
        }

        var verdict: HydrangeaTraceOpen<HydrangeaTraceAttribution.Verdict>?
        var sourceSeq: UInt64?
        var process: HydrangeaTraceProcess?
        let body: HydrangeaTraceBody
        switch label {
        case "command":
            guard let argv = strings("argv"), let cwd = string("cwd") else { return nil }
            var slot: HydrangeaTracePipelineSlot?
            if case .object(let p)? = f["pipeline"], case .int(let id)? = p["id"],
                case .int(let index)? = p["index"], case .int(let length)? = p["length"]
            {
                slot = HydrangeaTracePipelineSlot(id: Int(id), index: Int(index), length: Int(length))
            }
            body = .shellCommand(HydrangeaTraceShellCommand(
                argv: argv, cwd: cwd, exitCode: int("exitCode"), durationMs: int("durationMs"),
                pipeline: slot, shellID: row.shellID))
        case "directory":
            guard let from = string("from"), let to = string("to") else { return nil }
            body = activity(.cd, from: from, to: to)
        case "environment":
            guard let op = string("op"), let names = strings("names") else { return nil }
            body = activity(.export, op: op, names: names)
        case "redirect":
            guard let op = string("op"), let fd = int("fd") else { return nil }
            body = activity(.redirect, op: op, fd: fd, target: string("target"), payload: payload)
        case "substitution":
            body = activity(.substitution, payload: payload)
        case "pipe":
            guard let pipelineID = int("pipelineID"), let fromIndex = int("fromIndex"),
                let toIndex = int("toIndex")
            else { return nil }
            body = activity(
                .pipe, pipelineID: pipelineID, fromIndex: fromIndex, toIndex: toIndex,
                fromText: string("fromText") ?? "", toText: string("toText") ?? "",
                payload: payload)
        case "fallback":
            guard let reason = string("reason"), let input = string("input") else { return nil }
            body = activity(.fallback, reason: reason, input: input)
        case "policy":
            guard let lever = string("lever"), let value = string("value"),
                let action = string("action"), let note = string("note")
            else { return nil }
            body = activity(.policy, lever: lever, value: value, action: action, note: note)
        case "dropped":
            guard let count = uint64("count") else { return nil }
            body = .gap(HydrangeaTraceGap(
                source: .known(.shell), reason: .known(.shellDropped), count: count))
        case "kernel":
            guard let gate = string("gate"), let target = string("target"),
                let verdictText = string("verdict"), let command = string("command"),
                let pid = int("pid"), let guestSeq = uint64("guestSeq")
            else { return nil }
            verdict = HydrangeaTraceOpen(rawValue: verdictText)
            sourceSeq = guestSeq
            let pid32 = UInt32(exactly: pid)
            process = HydrangeaTraceProcess(pid: pid32, comm: command, role: .known(.unknown))
            switch gate {
            case "exec":
                body = .processExec(HydrangeaTraceProcessExec(
                    path: target, comm: command, pid: pid32 ?? 0))
            case "write":
                body = .fileWrite(HydrangeaTraceFileWrite(
                    path: target, op: HydrangeaTraceOpen(rawValue: string("operation") ?? "openForWrite"),
                    scope: .known(.unknown)))
            case "credentialRead":
                body = .credentialRead(HydrangeaTraceCredentialRead(path: target, via: .known(.kernel)))
            case "connect":
                let parsed = HydrangeaTraceScopes.parseConnect(target)
                let port = int("port") ?? parsed.port
                body = .networkConnect(HydrangeaTraceNetworkConnect(
                    family: .known(parsed.family), address: parsed.address, port: port,
                    scope: .known(HydrangeaTraceScopes.networkScope(
                        family: parsed.family, address: parsed.address, port: port, layout: nil))))
            default:
                var raw = f
                raw["type"] = .string(legacyKernelType)
                body = .unknown(type: legacyKernelType, raw: raw)
            }
        default:
            return nil
        }

        return HydrangeaTraceEvent(
            seq: UInt64(row.id), generation: 0, atMs: row.atMs,
            sessionID: SessionID(rawValue: row.sessionID),
            attribution: HydrangeaTraceAttribution(
                turn: nil, step: .legacy, host: host, environment: environment,
                process: process, source: .known(.legacy), sourceSeq: sourceSeq,
                coverage: .unknown, verdict: verdict),
            body: body)
    }
}

import Foundation
import HydrangeaProtocol
import HydrangeadControl
import HydrangeadCore

// `hydrangead control ...`: a control-protocol v1 client for operators and scripts. Every reply is
// printed as JSON (ProtocolJSON: sorted keys, dates as seconds since 2001); an `error` reply goes to
// stderr as `<code>: <message>` with exit status 1.

let controlUsage = """
    usage: hydrangead control [--config <path> | --socket <path>] <verb> [arguments]
      status | check | ping
      sessions | start <backend> [text] | input <session> <text> | stop <session>
      events <session> [after [wait-seconds]] | follow <session>
      lease <session> <backend> | release <token>
      approvals | approve <approval> | deny <approval> [reason]
      pair open | pair close <window> | pair requests | pair accept <request> |
      pair decline <request> | pair join <code> | pair devices | pair revoke <device>
      mesh peers [options]                      the hosts this node dials (needs mesh.view)
      mesh sessions [options]                   their projects and sessions, one page at a time
      mesh transcript <host> <session> [after] [options]
      mesh follow <host> <session>              a session's transcript, one event per line, live
      mesh presence [options]                   the runner cards the mesh publishes
      mesh diff <host> <session> [options]      a session's diff
        options: --host <device> (repeatable) | --project <id-or-repo-key> | --limit <n> |
        --max-bytes <n> | --page <token> | --after <epoch:generation:sequence> | --wait <seconds>
    """

enum ControlCommand {
    static func run(_ arguments: [String]) async -> Int32 {
        var arguments = arguments[...]
        var socketPath: String?
        var configPath: String?
        while let first = arguments.first, first.hasPrefix("--") {
            arguments = arguments.dropFirst()
            switch first {
            case "--socket": socketPath = arguments.popFirst()
            case "--config": configPath = arguments.popFirst()
            default: return usageFailure("unknown option \(first)")
            }
        }
        let path: String
        if let socketPath {
            path = socketPath
        } else {
            do {
                path = try resolveConfiguration(configPath).controlSocketPath
            } catch {
                return failure(String(describing: error))
            }
        }
        let words = Array(arguments)
        if words.count == 2, words[0] == "follow" {
            return await follow(SessionID(rawValue: words[1]), path: path)
        }
        if words.first == "mesh", words.dropFirst().first == "follow" {
            guard let target = HydrangeadMeshWords.followTarget(words.dropFirst()) else {
                return usageFailure(nil)
            }
            return await meshFollow(host: target.host, target.session, path: path)
        }
        guard let request = request(words) else { return usageFailure(nil) }
        do {
            let client = try await HydrangeadControlClient.connect(
                path: path, client: "hydrangead control")
            defer { client.close() }
            let reply = try await client.send(request)
            switch reply {
            case .error(let error):
                return failure("\(error.code.rawValue): \(error.message)", code: 1)
            case .check(let report):
                FileHandle.standardOutput.write(Data(report.text.utf8))
                return 0
            default:
                print(try render(reply))
                return 0
            }
        } catch let error as ControlError {
            return failure("\(error.code.rawValue): \(error.message)", code: 1)
        } catch {
            return failure(String(describing: error), code: 1)
        }
    }

    /// Print a session's events, one JSON object per line (`{"cursor": n, "event": {...}}`), reading
    /// on with a long wait until the session ends.
    static func follow(_ session: SessionID, path: String) async -> Int32 {
        do {
            let client = try await HydrangeadControlClient.connect(
                path: path, client: "hydrangead control")
            defer { client.close() }
            var cursor: UInt64 = 0
            while true {
                let page = try await client.sessionEvents(session, after: cursor, waitSeconds: 30)
                for entry in page.events {
                    let data = try ProtocolJSON.encode(
                        entry, wireDialect: HydrangeadControlAPI.wireDialect)
                    print(String(decoding: data, as: UTF8.self))
                }
                if let missed = page.missed {
                    FileHandle.standardError.write(
                        Data("hydrangead: \(missed) events were dropped before this point\n".utf8))
                }
                cursor = page.next
                if page.finished { return 0 }
            }
        } catch let error as ControlError {
            return failure("\(error.code.rawValue): \(error.message)", code: 1)
        } catch {
            return failure(String(describing: error), code: 1)
        }
    }

    /// Print a remote session's transcript, one event per line (the event as JSON), following it
    /// with long waits until the node's view of it ends (node tenancy T4; needs `mesh.view`).
    static func meshFollow(host: String, _ session: SessionID, path: String) async -> Int32 {
        do {
            let client = try await HydrangeadControlClient.connect(
                path: path, client: "hydrangead control")
            defer { client.close() }
            var after: UInt64?
            let clock = ContinuousClock()
            while true {
                let asked = clock.now
                let page = try await client.meshTranscript(
                    ControlMeshTranscriptRequest(
                        host: host, sessionID: session, after: after, waitSeconds: 30))
                for event in page.events {
                    let data = try ProtocolJSON.encode(
                        event, wireDialect: HydrangeadControlAPI.wireDialect)
                    print(String(decoding: data, as: UTF8.self))
                }
                if page.missed == true {
                    FileHandle.standardError.write(
                        Data("hydrangead: events were missed before this point\n".utf8))
                }
                after = page.next
                // Whatever the daemon names (an unknown reason too), a view that ended ends the follow.
                if let ended = page.ended {
                    FileHandle.standardError.write(
                        Data("hydrangead: the view of this session ended: \(ended)\n".utf8))
                    return 0
                }
                // An empty page that came back long before its wait is not a reason to ask again at
                // once: pace a daemon that does not park.
                if page.events.isEmpty, clock.now - asked < .seconds(1) {
                    try await Task.sleep(for: .seconds(1))
                }
            }
        } catch let error as ControlError {
            return failure("\(error.code.rawValue): \(error.message)", code: 1)
        } catch {
            return failure(String(describing: error), code: 1)
        }
    }

    /// `mesh peers|sessions|transcript|presence|diff ...` (node tenancy T4); nil when the words do
    /// not form one, which the command answers with usage. (`mesh follow` is handled by
    /// ``run(_:)``, which loops; the words are parsed by ``HydrangeadMeshWords``.)
    static func meshRequest(_ words: ArraySlice<String>) -> ControlRequest? {
        HydrangeadMeshWords.request(words)
    }

    static func request(_ words: [String]) -> ControlRequest? {
        func text(_ from: Int) -> String { words.dropFirst(from).joined(separator: " ") }
        switch (words.first, words.count) {
        case ("status", 1): return .status
        case ("check", 1): return .check
        case ("ping", 1): return .ping
        case ("sessions", 1): return .sessions
        case ("start", 2...):
            guard let backend = BackendID(rawValue: words[1]) else { return nil }
            return .sessionStart(
                ControlSessionStart(
                    backend: backend, input: words.count > 2 ? AgentInput(text: text(2)) : nil))
        case ("input", 3...):
            return .sessionInput(
                ControlSessionInput(
                    sessionID: SessionID(rawValue: words[1]), input: AgentInput(text: text(2))))
        case ("stop", 2): return .sessionStop(ControlSessionStop(sessionID: SessionID(rawValue: words[1])))
        case ("events", 2...4):
            let after = words.count > 2 ? UInt64(words[2]) : nil
            let wait = words.count > 3 ? Double(words[3]) : nil
            if (words.count > 2 && after == nil) || (words.count > 3 && wait == nil) { return nil }
            return .sessionEvents(
                ControlSessionEventsRequest(
                    sessionID: SessionID(rawValue: words[1]), after: after, waitSeconds: wait))
        case ("lease", 3):
            guard let backend = BackendID(rawValue: words[2]) else { return nil }
            return .leaseOpen(ControlLeaseOpen(sessionID: SessionID(rawValue: words[1]), backend: backend))
        case ("release", 2): return .leaseRelease(ControlLeaseRelease(token: words[1]))
        case ("approvals", 1): return .approvals
        case ("approve", 2):
            return .approvalResolve(
                ControlApprovalResolve(approvalID: ApprovalID(rawValue: words[1]), decision: .allow()))
        case ("deny", 2...):
            return .approvalResolve(
                ControlApprovalResolve(
                    approvalID: ApprovalID(rawValue: words[1]),
                    decision: .deny(reason: words.count > 2 ? text(2) : nil)))
        case ("mesh", 2...): return meshRequest(words.dropFirst())
        case ("pair", 2...):
            switch (words[1], words.count) {
            case ("open", 2): return .pairingOpen
            case ("close", 3): return .pairingClose(ControlPairingClose(windowID: words[2]))
            case ("requests", 2): return .pairingRequests
            case ("accept", 3):
                return .pairingRespond(ControlPairingRespond(requestID: words[2], approve: true))
            case ("decline", 3):
                return .pairingRespond(ControlPairingRespond(requestID: words[2], approve: false))
            case ("join", 3): return .pairingJoin(ControlPairingJoin(code: words[2]))
            case ("devices", 2): return .pairedDevices
            case ("revoke", 3): return .pairedDeviceRevoke(ControlDeviceRevoke(deviceID: words[2]))
            default: return nil
            }
        default: return nil
        }
    }

    /// The reply frame's JSON view, pretty-printed.
    static func render(_ reply: ControlReply) throws -> String {
        let data = try ProtocolJSON.encode(
            ControlReplyFrame(id: 0, reply: reply), wireDialect: HydrangeadControlAPI.wireDialect)
        let object = try JSONSerialization.jsonObject(with: data)
        let pretty = try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: pretty, as: UTF8.self)
    }

    static func usageFailure(_ message: String?) -> Int32 {
        failure((message.map { $0 + "\n" } ?? "") + controlUsage)
    }

    static func failure(_ message: String, code: Int32 = 2) -> Int32 {
        FileHandle.standardError.write(Data("hydrangead: \(message)\n".utf8))
        return code
    }
}

/// The configuration at `path`, else the default file when present, else the defaults.
func resolveConfiguration(_ path: String?) throws -> HydrangeadConfiguration {
    if let path { return try HydrangeadConfiguration.load(from: path) }
    if FileManager.default.fileExists(atPath: defaultConfigurationPath) {
        return try HydrangeadConfiguration.load(from: defaultConfigurationPath)
    }
    return HydrangeadConfiguration()
}

let defaultConfigurationPath = "/etc/hydrangead/config.json"
